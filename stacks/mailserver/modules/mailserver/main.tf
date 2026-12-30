variable "tls_secret_name" {}
variable "tier" { type = string }
# ADR-0066: the restart group of this module's namespace and pods, one entry of
# local.restart_groups from the stack root (terragrunt.hcl generates it).
variable "restart_group" {
  type = object({
    group          = string
    class          = string
    gpu_class      = string
    hub            = bool
    ns_labels      = map(string)
    ns_annotations = map(string)
  })
}
variable "nfs_server" { type = string }
variable "redis_host" { type = string }
locals {
  # Raise by one after changing secret/platform mailserver_accounts: ESO then
  # renders postfix-accounts.cf again and Reloader restarts the mailserver.
  mailserver_accounts_version = 3
}

resource "kubernetes_namespace" "mailserver" {
  metadata {
    name = "mailserver"
    labels = merge({
      tier = var.tier
    }, var.restart_group.ns_labels)
    # connecting via localhost does not seem to work?
    # labels = {
    #   "istio-injection" : "enabled"
    # }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

resource "kubernetes_config_map" "mailserver_env_config" {
  metadata {
    name      = "mailserver.env.config"
    namespace = kubernetes_namespace.mailserver.metadata[0].name
    labels = {
      app = "mailserver"
    }
    annotations = {
      "reloader.stakater.com/match" = "true"
    }
  }

  data = {
    DMS_DEBUG = "0"
    # LOG_LEVEL                              = "debug"
    ENABLE_CLAMAV       = "0"
    ENABLE_AMAVIS       = "0"
    ENABLE_FAIL2BAN     = "0"
    ENABLE_FETCHMAIL    = "0"
    ENABLE_POSTGREY     = "0"
    ENABLE_SASLAUTHD    = "0"
    ENABLE_SPAMASSASSIN = "0"
    ENABLE_RSPAMD       = "1"
    ENABLE_OPENDKIM     = "0"
    ENABLE_OPENDMARC    = "0"
    # Rspamd uses the shared Redis (override.d/redis.conf), so DMS's internal
    # Valkey stays off. The old name ENABLE_RSPAMD_REDIS is ignored since DMS 17.
    ENABLE_RSPAMD_VALKEY = "0"
    RSPAMD_LEARN         = "1"
    # Daily DMARC aggregate reports to the domains that sent us mail and ask
    # for them (rua). Rspamd keeps the data in the shared Redis above; a cron
    # job sends them at 00:30 from POSTMASTER_ADDRESS (postmaster@, the
    # default) through Brevo. Sending only: our own _dmarc record has no rua,
    # because Viktor does not want to receive reports (2026-12-21). Viktor
    # chose to send them on 2026-12-25.
    RSPAMD_DMARC_REPORTS = "1"
    # IMAP ACLs: grants come from dovecot-shares.cf in the config map. The
    # folder separator is "/" with this on (was "."), and the grants live on
    # the state volume /var/mail-state.
    ENABLE_SHARED_MAILBOXES = "1"
    # DISABLED 2026-07-08: postsrsd 1.10 deterministically busy-loops at ~100%
    # CPU without binding tcp:10001/10002 on a fresh start (independent of args
    # / secret / node) — so sender_canonical_maps=tcp:10001 makes postfix 451
    # ALL mail after any pod restart. This is the chronic spin noted in
    # mailserver.md (2026-07-03), but the documented remedy (restart/delete pod)
    # NO LONGER heals it. Disabled to keep mail durable across restarts; the
    # cost is SPF-safe envelope rewriting for the handful of externally-
    # forwarding aliases. Triggered by the ADR-0019 backup-mx O5 scale-to-zero
    # test. DECISION 2026-07-08 (Viktor): leave SRS OFF permanently — the fix
    # needs postsrsd 2.x (socketmap-only; no official image, so it'd mean
    # building ghcr.io/viktorbarzin/postsrsd + a sidecar), not worth it for ~3
    # forwarding aliases. postsrsd 1.10 stays unused.
    ENABLE_SRS                             = "0"
    ONE_DIR                                = "1"
    OVERRIDE_HOSTNAME                      = "mail.viktorbarzin.me"
    POSTFIX_MESSAGE_SIZE_LIMIT             = 1024 * 1024 * 200 # 200 MB
    POSTFIX_REJECT_UNKNOWN_CLIENT_HOSTNAME = "1"
    # TLS_LEVEL                              = "intermediate"
    DEFAULT_RELAY_HOST = "[smtp-relay.brevo.com]:587"
    SPOOF_PROTECTION   = "1"
    SSL_TYPE           = "manual"
    SSL_CERT_PATH      = "/tmp/ssl/tls.crt"
    SSL_KEY_PATH       = "/tmp/ssl/tls.key"
    # DMS's own PROXY protocol listeners (Postfix 12525/10587/10465, Dovecot
    # 10993) for OPNsense HAProxy, which reaches them through the NodePorts of
    # Service mailserver-proxy. That Service keeps the source address
    # (externalTrafficPolicy Local), so only OPNsense's VLAN 20 address may
    # send a PROXY header. Dovecot drops other sources itself; for Postfix DMS
    # installs nftables rules (PROXY_PROTOCOL_FIREWALL defaults to 1, needs
    # NET_ADMIN). Anyone else, LAN devices and pods included, cannot forge a
    # client IP (a forged 127.0.0.1 used to skip rspamd); their mail goes
    # through OPNsense like everyone's and is scanned as untrusted.
    PROXY_PROTOCOL_TRUSTED_NETWORKS = "10.0.20.1/32"
  }
}

resource "kubernetes_config_map" "mailserver_config" {
  metadata {
    name      = "mailserver.config"
    namespace = kubernetes_namespace.mailserver.metadata[0].name

    labels = {
      app = "mailserver"
    }
    annotations = {
      "reloader.stakater.com/match" = "true"
    }
  }

  data = {
    # Actual mail settings
    "postfix-main.cf" = var.postfix_cf

    # backup-mx (ADR-0019): permit the Oracle relay's WireGuard tunnel IP
    # (10.3.2.10) past reject_unknown_client_hostname — a private tunnel IP has
    # no PTR, so the drain would otherwise 450-defer forever. A cidr map is read
    # directly (no postmap). `OK` clears only the client/helo/sender phase;
    # relay control (smtpd_relay_restrictions) still applies, so this grants NO
    # relay ability — deliberately NOT using mynetworks. See postfix_cf where it
    # is wired into smtpd_sender_restrictions.
    "backup-mx-permit.cidr" = "10.3.2.10/32 OK\n"

    # SPOOF_PROTECTION lets an account send only from its own address and its
    # aliases. me@ may also send from any address of the domain, without
    # changing where that address's mail goes (2026-12-25).
    "postfix-senders.cf" = "@viktorbarzin.me me@viktorbarzin.me\n"

    # Shared mailboxes (ENABLE_SHARED_MAILBOXES): me@ sees spam@ (the
    # catch-all) as shared/spam@viktorbarzin.me/<folder> and may read, flag,
    # move and delete there, so Viktor's devices need only the me@ login.
    # Read marks stay private to each user. Rights are per folder and not
    # inherited. alertmanager@, alarm-valchedrym@ and persona@ were shared
    # for a few hours on 2026-12-25 and dropped: they hold only old bounces
    # and test mail.
    "dovecot-shares.cf" = <<-EOF
    spam@viktorbarzin.me|INBOX|me@viktorbarzin.me|lookup read write write-seen write-deleted insert expunge
    spam@viktorbarzin.me|Junk|me@viktorbarzin.me|lookup read write write-seen write-deleted insert expunge
    spam@viktorbarzin.me|Archive|me@viktorbarzin.me|lookup read write write-seen write-deleted insert expunge
    EOF

    # Per-user Dovecot sieve for the paperless-ngx ingest mailbox: DMS installs
    # any /tmp/docker-mailserver/<login>.dovecot.sieve at startup. ConfigMap
    # keys can't contain '@', so the key is sanitized ("-at-") and the
    # volume_mount below restores the real filename.
    "docs-at-viktorbarzin.me.dovecot.sieve" = file("${path.module}/extra/docs-at-viktorbarzin.me.dovecot.sieve")
    # me@ files the NAS's own UPS emails into Archive as read, so a few-second
    # transfer does not notify; Alertmanager's UPSOnBatteryEmail covers real
    # outages (2026-11-10).
    "me-at-viktorbarzin.me.dovecot.sieve" = file("${path.module}/extra/me-at-viktorbarzin.me.dovecot.sieve")
    # spam@ files the E2E probe into its own E2E folder, which is not shared
    # with me@, so the probe does not notify Viktor's devices (2026-12-27).
    "spam-at-viktorbarzin.me.dovecot.sieve" = file("${path.module}/extra/spam-at-viktorbarzin.me.dovecot.sieve")

    # Rspamd DKIM signing configuration
    "dkim_signing.conf" = <<-EOF
    enabled = true;
    sign_authenticated = true;
    sign_local = true;
    use_domain = "header";
    use_redis = false;
    use_esld = true;
    selector = "mail2026b";
    path = "/tmp/docker-mailserver/rspamd/dkim/viktorbarzin.me/mail2026b.private";
    domain {
        viktorbarzin.me {
            path = "/tmp/docker-mailserver/rspamd/dkim/viktorbarzin.me/mail2026b.private";
            selector = "mail2026b";
        }
    }
    EOF
    # Rspamd: score mail drained from the backup MX (ADR-0019) against the
    # ORIGINAL sender IP, not the WireGuard tunnel IP. Without this, rspamd
    # treats 10.3.2.10 as local (local_addrs covers 10/8) and skips the scan
    # entirely — verified 2026-07-08 on the O5 drained mail (no X-Spamd
    # headers, no milter consult): the backup MX was a clean bypass around
    # spam filtering. ip_map strategy: hops whose IP is in the map are
    # skipped; the first unrecognized Received IP (the one mx2 stamped for
    # the real client) becomes the scan subject — RBL/reputation parity with
    # direct mail. Direct mail is untouched (first hop already unrecognized).
    "external_relay.conf" = <<-EOF
    enabled = true;
    rules {
        BACKUP_MX_DRAIN {
            strategy = "ip_map";
            ip_map = ["10.3.2.10/32"];
        }
    }
    EOF
    # Rspamd force_actions: cap the drain stream's action ladder at
    # add_header (tag + fold), never reject — a 5xx to the drain makes mx2
    # bounce, and mx2 can never deliver a DSN (egress 25 blocked), so a
    # false-positive reject would be SILENT mail loss (ADR-0019 never-lose
    # rule). Keyed on the BACKUP_MX_DRAIN symbol the external_relay rule
    # stamps — a settings ip=10.3.2.10 match does NOT work here (verified
    # 2026-07-08: external_relay rewrites the IP before settings match it).
    # force_actions is a post-filter, so it sees the final verdict.
    "force_actions.conf" = <<-EOF
    rules {
        BACKUP_MX_DRAIN_NO_REJECT {
            action = "add header";
            expression = "BACKUP_MX_DRAIN";
            require_action = ["reject", "soft reject"];
            message = "capped to add_header: backup-MX drain is never rejected (ADR-0019)";
        }
        BRAND_DISPLAY_SPOOF_TO_JUNK {
            action = "add header";
            expression = "BRAND_DISPLAY_SPOOF";
            require_action = ["reject"];
            message = "capped to add_header: brand impersonation goes to Junk, never rejected";
        }
        # Follow the sender domain's own DMARC policy: mail failing DMARC for
        # a domain that publishes p=reject or p=quarantine (a forged
        # @paypal.com) goes at least to Junk, instead of only adding to the
        # score. least = true makes Junk a floor, not a cap: a forgery
        # that also scores 11 or more is still rejected. The dmarc module's
        # own actions {} would cap it at Junk instead.
        DMARC_POLICY_TO_JUNK {
            action = "add header";
            expression = "DMARC_POLICY_REJECT | DMARC_POLICY_QUARANTINE";
            least = true;
        }
    }
    EOF
    # Rspamd DNS: blocklists (Spamhaus, URIBL, DNSWL, SURBL) refuse queries
    # that arrive through public resolvers. CoreDNS and pfSense both forward
    # to 8.8.8.8/1.1.1.1, so Spamhaus answered 127.255.255.254 and rspamd
    # disabled the lists (measured 2026-10-31: URIBL_BLOCKED/DNSWL_BLOCKED on
    # most scans, RBL_SPAMHAUS_BLOCKED_OPENRESOLVER). The unbound sidecar
    # resolves recursively from the home IP, which the lists answer. Cluster
    # DNS stays as a fallback so SPF/DKIM/DMARC lookups keep working if
    # unbound is down. override.d/options.inc is the file DMS's own
    # set-common-option writes; its keys merge over local.d/options.inc.
    "options.inc" = <<-EOF
    dns {
        nameserver = "master-slave:127.0.0.1:5335:10,10.96.0.10:53:1";
    }
    EOF
    # Rspamd's redis.conf holds a password, so the pod mounts it from the
    # mailserver-rspamd-redis Secret (kubernetes_manifest.rspamd_redis). This
    # copy is no longer mounted. It stays for one commit so that changing
    # this ConfigMap does not add a Reloader restart on top of the Terraform
    # one (Recreate); remove it in a later commit.
    "redis.conf" = <<-EOF
    servers = "${var.redis_host}:6379";
    db = "5";
    EOF
    # Learn automatically from clear verdicts on top of the Junk-folder
    # learning RSPAMD_LEARN sets up. Bayes only starts scoring after 200
    # spam AND 200 ham learns (min_learns).
    "classifier-bayes.conf" = <<-EOF
    autolearn = true;
    EOF
    # Brand impersonation: the From display name names a brand ("Aws Web
    # Service", "Meta for Business") but the From domain is not one that
    # brand sends from. These mails authenticate for their own throwaway
    # domain (SPF, DKIM and DMARC pass), so they scored about -2.8 and
    # reached the inbox. No maintained open-source rule set covers this
    # (KAM.cf's brand rules also need a freemail sender; rspamd's
    # SPOOF_DISPLAY_NAME needs an address in the display name), so this is
    # built from rspamd's own multimap and composites. The two lists are
    # extra/rspamd/brand_*.map. Both symbols score 0; the composite scores.
    "multimap.conf" = <<-EOF
    BRAND_IN_FROM_NAME {
      type = "header";
      header = "From";
      filter = "email:name";
      regexp = true;
      map = "/etc/rspamd/override.d/brand_names.map";
      score = 0.0;
      description = "From display name names a brand";
    }
    BRAND_OWN_DOMAIN {
      type = "selector";
      selector = "from('mime'):domain";
      regexp = true;
      map = "/etc/rspamd/override.d/brand_domains.map";
      score = 0.0;
      description = "From domain is one a listed brand sends from";
    }
    EOF
    # +10 takes a fully authenticated mail (about -3) past add_header (6),
    # so it is filed in Junk. force_actions.conf caps it there: a wrong hit
    # is recoverable from Junk, a reject is not.
    "composites.conf" = <<-EOF
    BRAND_DISPLAY_SPOOF {
      expression = "BRAND_IN_FROM_NAME & !BRAND_OWN_DOMAIN";
      score = 10.0;
      policy = "leave";
      description = "Display name names a brand, From domain is not the brand's";
    }
    EOF
    # Authentication-Results header with the DKIM, SPF and DMARC verdicts
    # rspamd already computes, so mail clients (Thunderbird's DKIM Verifier)
    # read the result instead of doing their own DNS lookups (2026-12-28).
    # rspamd strips any Authentication-Results header that arrived with the
    # message first (remove = 0, the default), so a sender cannot forge one.
    # extended_spam_headers repeats DMS's local.d setting: override.d
    # replaces the whole module section.
    "milter_headers.conf" = <<-EOF
    extended_spam_headers = true;
    use = ["authentication-results"];
    EOF
    "brand_names.map"     = file("${path.module}/extra/rspamd/brand_names.map")
    "brand_domains.map"   = file("${path.module}/extra/rspamd/brand_domains.map")
    # Read by rspamd's stock WHITELIST_DMARC rule (-7 when DMARC passes for
    # a listed domain). Mounted straight into /etc/rspamd/local.d/maps.d:
    # docker-mailserver copies only override.d, and an override.d
    # whitelist.conf would replace every stock whitelist rule.
    "trusted_senders.map" = file("${path.module}/extra/rspamd/trusted_senders.map")
    # The E2E mail monitor sends a probe to smoke-test@ every 20 minutes.
    # no_stat keeps those probes out of Bayes: they were most of its 3,013
    # ham learns by 2026-12-07, against 5 spam learns.
    "settings.conf" = <<-EOF
    E2E_PROBE_NO_BAYES {
      priority = high;
      rcpt = "smoke-test@viktorbarzin.me";
      apply {
        flags = ["no_stat"];
      }
    }
    EOF
    # URIBL lists domains seen in spam links. The stock URIBL_MULTI rule
    # also checks the sending host's HELO, rDNS and envelope-sender domain,
    # and multi.uribl.com lists Brevo's sending hostname (sender-sib.com):
    # every mail sent through Brevo, the E2E probes included, got
    # URIBL_BLACK +7.5 and went to Junk. URIBL_LINKS is URIBL_MULTI without
    # those three checks. It is a new rule rather than an edit because
    # local.d appends to the stock checks list and override.d replaces
    # every RBL rule (both verified with rspamadm configdump, 2026-12-07).
    # Mounted straight into /etc/rspamd/local.d for the same reason as
    # trusted_senders.map.
    "rbl.conf" = <<-EOF
    rbls {
      URIBL_MULTI {
        enabled = false;
      }
      URIBL_LINKS {
        rbl = "multi.uribl.com";
        checks = ["emails", "dkim", "replyto", "urls", "content_urls"];
        ignore_defaults = true;
        exclude_users = false;
        emails_domainonly = true;
        selector {
          from_mime = "from('mime'):domain";
          mid = "header(Message-Id).regexp('@([^.]+.[^>]+)').last";
        }
        returnbits {
          URIBL_BLOCKED = 1;
          URIBL_BLACK = 2;
          URIBL_GREY = 4;
          URIBL_RED = 8;
        }
      }
    }
    EOF
    # Recursive resolver for rspamd only (the pod's resolv.conf is
    # unchanged). It binds all interfaces so the kubelet's TCP liveness probe
    # (which dials the pod IP) can connect, but access-control answers only
    # loopback clients. No DNSSEC validation (rspamd does not need it, and
    # validation would need a writable trust-anchor file).
    "unbound.conf" = <<-EOF
    server:
      interface: 0.0.0.0@5335
      access-control: 127.0.0.0/8 allow
      do-ip6: no
      username: ""
      chroot: ""
      directory: "/etc/unbound-pod"
      use-syslog: no
      logfile: ""
      verbosity: 0
      module-config: "iterator"
      qname-minimisation: yes
      harden-glue: yes
      hide-identity: yes
      hide-version: yes
      prefetch: yes
      num-threads: 1
      msg-cache-size: 16m
      rrset-cache-size: 32m
    EOF
    # Increase max IMAP connections per user+IP - all Roundcube connections come from same pod IP
    "dovecot.cf" = <<-EOF
    mail_max_userip_connections = 50
    # Throttle IMAP auth brute-force. CrowdSec handles the network-level
    # ban, this adds defense in depth at the auth layer — each failed
    # attempt waits 5s before responding, stretching a 1000-password
    # dictionary attack from <1s to ~85min. Addresses code-9mi.
    auth_failure_delay = 5s
    EOF
  }
}

# Rspamd Redis: Bayes (backend = redis), history and the replies module need
# it. Shared Redis, db 5 (the mailserver namespace is on the redis stack's
# client allowlist), as the ACL user mailserver: only this namespace's own key
# of Vault secret/redis/users (docs/runbooks/redis-acl.md). Bayes tokens carry
# no TTL until bayes_expiry sets one, and the shared instance evicts
# volatile-lru, so untimed tokens are never evicted. The match annotation lets
# Reloader, in search mode on the Deployment, restart it when the password
# changes (a sub_path mount does not see updates).
resource "kubernetes_manifest" "rspamd_redis" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "mailserver-rspamd-redis"
      namespace = kubernetes_namespace.mailserver.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "mailserver-rspamd-redis"
        template = {
          engineVersion = "v2"
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
          data = {
            "redis.conf" = <<-EOF
            servers = "${var.redis_host}:6379";
            db = "5";
            username = "mailserver";
            password = "{{ .password }}";
            EOF
          }
        }
      }
      data = [{
        secretKey = "password"
        remoteRef = {
          key      = "redis/users"
          property = "mailserver"
        }
      }]
    }
  }
}

# Mail secrets from Vault secret/platform, rendered by ESO so that no state
# holds them (ADR-0046).
locals {
  # postfix-virtual.cf: the aliases from Vault, then extra/aliases.txt,
  # dropping an alias whose source and target are both real mailboxes (and
  # different). Without this filter, docker-mailserver emits two passwd-file
  # userdb lines for the source address, its own mailbox home plus the alias
  # target's home, and Dovecot logs 'exists more than once' on every auth
  # lookup. Aliases that forward to external addresses or to self are kept.
  postfix_virtual_template = join("", [
    "{{- $acc := .accounts | fromJson -}}",
    "{{- $out := list -}}",
    "{{- range $line := splitList \"\\n\" (printf \"%s%s\" (.aliases | fromJson) `${file("${path.module}/extra/aliases.txt")}`) -}}",
    "{{- $p := splitList \" \" $line -}}",
    "{{- $keep := true -}}",
    "{{- if eq (len $p) 2 -}}{{- if and (hasKey $acc (index $p 0)) (hasKey $acc (index $p 1)) (ne (index $p 0) (index $p 1)) -}}{{- $keep = false -}}{{- end -}}{{- end -}}",
    "{{- if $keep -}}{{- $out = append $out $line -}}{{- end -}}",
    "{{- end -}}",
    "{{- join \"\\n\" $out -}}",
  ])
  # postfix-accounts.cf: one user|bcrypt-hash line per mailbox, no newline at
  # the end. bcrypt uses a new salt on every render, so this Secret's
  # ExternalSecret renders only when it changes (refreshPolicy OnChange),
  # for example when local.mailserver_accounts_version is raised.
  postfix_accounts_template = join("", [
    "{{- $out := list -}}",
    "{{- range $user, $pass := (.accounts | fromJson) -}}{{- $out = append $out (printf \"%s|%s\" $user (bcrypt $pass)) -}}{{- end -}}",
    "{{- join \"\\n\" $out -}}",
  ])
}

# The DKIM private keys, mounted into OpenDKIM's and Rspamd's key paths.
resource "kubernetes_manifest" "opendkim_key" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "mailserver.opendkim.key"
      namespace = kubernetes_namespace.mailserver.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef  = { name = "vault-kv", kind = "ClusterSecretStore" }
      target = {
        name           = "mailserver.opendkim.key"
        creationPolicy = "Owner"
        template = {
          type          = "Opaque"
          engineVersion = "v2"
          metadata      = { labels = { app = "mailserver" } }
          data = {
            "viktorbarzin.me-mail.key"      = "{{ .opendkim | fromJson }}"
            "viktorbarzin.me-mail2026b.key" = "{{ .dkim_2026b }}"
          }
        }
      }
      data = [
        { secretKey = "opendkim", remoteRef = { key = "platform", property = "mailserver_opendkim_key" } },
        { secretKey = "dkim_2026b", remoteRef = { key = "platform", property = "mailserver_dkim_key_2026b" } },
      ]
    }
  }
}

# postfix-virtual.cf and the Brevo relay credentials (sasl_passwd). A change
# in Vault reaches the Secret within the refresh interval, and Reloader
# restarts the mailserver (subPath mounts do not see updates).
resource "kubernetes_manifest" "postfix_secrets" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "mailserver-postfix"
      namespace = kubernetes_namespace.mailserver.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef  = { name = "vault-kv", kind = "ClusterSecretStore" }
      target = {
        name           = "mailserver-postfix"
        creationPolicy = "Owner"
        template = {
          type          = "Opaque"
          engineVersion = "v2"
          metadata = {
            labels      = { app = "mailserver" }
            annotations = { "reloader.stakater.com/match" = "true" }
          }
          data = {
            "postfix-virtual.cf" = local.postfix_virtual_template
            "sasl_passwd"        = "{{ .sasl | fromJson }}"
          }
        }
      }
      data = [
        { secretKey = "accounts", remoteRef = { key = "platform", property = "mailserver_accounts" } },
        { secretKey = "aliases", remoteRef = { key = "platform", property = "mailserver_aliases" } },
        { secretKey = "sasl", remoteRef = { key = "platform", property = "mailserver_sasl_passwd" } },
      ]
    }
  }
}

# postfix-accounts.cf. Reloader restarts the mailserver when it changes.
resource "kubernetes_manifest" "postfix_accounts" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "mailserver-accounts"
      namespace = kubernetes_namespace.mailserver.metadata[0].name
      annotations = {
        "force-sync" = tostring(local.mailserver_accounts_version)
      }
    }
    spec = {
      refreshPolicy  = "OnChange"
      secretStoreRef = { name = "vault-kv", kind = "ClusterSecretStore" }
      target = {
        name           = "mailserver-accounts"
        creationPolicy = "Owner"
        template = {
          type          = "Opaque"
          engineVersion = "v2"
          metadata = {
            labels      = { app = "mailserver" }
            annotations = { "reloader.stakater.com/match" = "true" }
          }
          data = {
            "postfix-accounts.cf" = local.postfix_accounts_template
          }
        }
      }
      data = [
        { secretKey = "accounts", remoteRef = { key = "platform", property = "mailserver_accounts" } },
      ]
    }
  }
}

resource "kubernetes_persistent_volume_claim" "data_encrypted" {
  wait_until_bound = false
  metadata {
    name      = "mailserver-data-encrypted"
    namespace = kubernetes_namespace.mailserver.metadata[0].name
    annotations = {
      "resize.topolvm.io/threshold"     = "10%"
      "resize.topolvm.io/increase"      = "100%"
      "resize.topolvm.io/storage_limit" = "10Gi"
    }
  }
  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = "proxmox-lvm-encrypted"
    resources {
      requests = {
        storage = "5Gi"
      }
    }
  }
  lifecycle {
    # pvc-autoresizer expands this PVC up to storage_limit; ignore drift on
    # requests.storage. To bump the floor manually: temporarily remove this
    # block, apply the new size, re-add the block, apply again.
    ignore_changes = [spec[0].resources[0].requests]
  }
}

resource "kubernetes_deployment" "mailserver" {
  depends_on = [kubernetes_manifest.rspamd_redis]
  metadata {
    name      = "mailserver"
    namespace = kubernetes_namespace.mailserver.metadata[0].name
    labels = {
      "app" = "mailserver"
      tier  = var.tier
    }
    annotations = {
      "reloader.stakater.com/search" = "true"
      # The cert and key are subPath mounts, which the kubelet never refreshes,
      # so Postfix and Dovecot keep serving the old certificate until the pod
      # restarts. Reloader restarts it when renew-tls updates tls-secret.
      "secret.reloader.stakater.com/reload" = var.tls_secret_name
    }
  }
  spec {
    replicas = "1"
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = {
        "app" = "mailserver"
      }
    }
    template {
      metadata {
        labels = {
          "app"  = "mailserver"
          "role" = "mail"
        }
      }
      spec {
        priority_class_name = var.restart_group.class
        image_pull_secrets {
          name = module.loop.image_pull_secret
        }
        init_container {
          name  = module.loop.init.name
          image = module.loop.init.image
          args  = module.loop.init.args
          volume_mount {
            name       = module.loop.volume
            mount_path = module.loop.mount_path
          }
        }
        container {
          name              = "docker-mailserver"
          image             = "mailserver/docker-mailserver:18.1.2"
          image_pull_policy = "IfNotPresent"
          # NET_ADMIN lets DMS install the nftables rules that restrict its
          # Postfix PROXY protocol ports to PROXY_PROTOCOL_TRUSTED_NETWORKS. DMS
          # refuses to start without it while PROXY_PROTOCOL_FIREWALL is 1. The
          # rules live in the pod's own network namespace. Fail2ban stays off;
          # CrowdSec owns brute-force bans.
          security_context {
            capabilities {
              add = ["NET_ADMIN"]
            }
          }

          volume_mount {
            name       = "config-tls"
            mount_path = "/tmp/ssl/tls.key"
            sub_path   = "tls.key"
            read_only  = true
          }
          volume_mount {
            name       = "config-tls"
            mount_path = "/tmp/ssl/tls.crt"
            sub_path   = "tls.crt"
            read_only  = true
          }
          volume_mount {
            name       = "accounts"
            mount_path = "/tmp/docker-mailserver/postfix-accounts.cf"
            sub_path   = "postfix-accounts.cf"
            read_only  = true
          }
          volume_mount {
            name       = "config"
            mount_path = "/tmp/docker-mailserver/postfix-main.cf"
            sub_path   = "postfix-main.cf"
            read_only  = true
          }
          volume_mount {
            name       = "config"
            mount_path = "/tmp/docker-mailserver/backup-mx-permit.cidr"
            sub_path   = "backup-mx-permit.cidr"
            read_only  = true
          }
          volume_mount {
            name       = "config"
            mount_path = "/tmp/docker-mailserver/postfix-senders.cf"
            sub_path   = "postfix-senders.cf"
            read_only  = true
          }
          volume_mount {
            name       = "config"
            mount_path = "/tmp/docker-mailserver/dovecot-shares.cf"
            sub_path   = "dovecot-shares.cf"
            read_only  = true
          }
          volume_mount {
            name       = "postfix-secrets"
            mount_path = "/tmp/docker-mailserver/postfix-virtual.cf"
            sub_path   = "postfix-virtual.cf"
            read_only  = true
          }
          volume_mount {
            name       = "config"
            mount_path = "/tmp/docker-mailserver/docs@viktorbarzin.me.dovecot.sieve"
            sub_path   = "docs-at-viktorbarzin.me.dovecot.sieve"
            read_only  = true
          }
          volume_mount {
            name       = "config"
            mount_path = "/tmp/docker-mailserver/me@viktorbarzin.me.dovecot.sieve"
            sub_path   = "me-at-viktorbarzin.me.dovecot.sieve"
            read_only  = true
          }
          volume_mount {
            name       = "config"
            mount_path = "/tmp/docker-mailserver/spam@viktorbarzin.me.dovecot.sieve"
            sub_path   = "spam-at-viktorbarzin.me.dovecot.sieve"
            read_only  = true
          }
          volume_mount {
            name       = "config"
            mount_path = "/tmp/docker-mailserver/dovecot.cf"
            sub_path   = "dovecot.cf"
            read_only  = true
          }
          volume_mount {
            name       = "opendkim-key"
            mount_path = "/tmp/docker-mailserver/rspamd/dkim/viktorbarzin.me/mail2026b.private"
            sub_path   = "viktorbarzin.me-mail2026b.key"
            read_only  = true
          }
          volume_mount {
            name       = "config"
            mount_path = "/tmp/docker-mailserver/rspamd/override.d/dkim_signing.conf"
            sub_path   = "dkim_signing.conf"
            read_only  = true
          }
          volume_mount {
            name       = "config"
            mount_path = "/tmp/docker-mailserver/rspamd/override.d/external_relay.conf"
            sub_path   = "external_relay.conf"
            read_only  = true
          }
          volume_mount {
            name       = "config"
            mount_path = "/tmp/docker-mailserver/rspamd/override.d/force_actions.conf"
            sub_path   = "force_actions.conf"
            read_only  = true
          }
          volume_mount {
            name       = "config"
            mount_path = "/tmp/docker-mailserver/rspamd/override.d/options.inc"
            sub_path   = "options.inc"
            read_only  = true
          }
          volume_mount {
            name       = "rspamd-redis"
            mount_path = "/tmp/docker-mailserver/rspamd/override.d/redis.conf"
            sub_path   = "redis.conf"
            read_only  = true
          }
          volume_mount {
            name       = "config"
            mount_path = "/tmp/docker-mailserver/rspamd/override.d/classifier-bayes.conf"
            sub_path   = "classifier-bayes.conf"
            read_only  = true
          }
          dynamic "volume_mount" {
            for_each = ["multimap.conf", "composites.conf", "settings.conf", "milter_headers.conf", "brand_names.map", "brand_domains.map"]
            content {
              name       = "config"
              mount_path = "/tmp/docker-mailserver/rspamd/override.d/${volume_mount.value}"
              sub_path   = volume_mount.value
              read_only  = true
            }
          }
          volume_mount {
            name       = "config"
            mount_path = "/etc/rspamd/local.d/rbl.conf"
            sub_path   = "rbl.conf"
            read_only  = true
          }
          volume_mount {
            name       = "config"
            mount_path = "/etc/rspamd/local.d/maps.d/dmarc_whitelist.inc.local"
            sub_path   = "trusted_senders.map"
            read_only  = true
          }
          volume_mount {
            name       = "data"
            mount_path = "/var/mail"
            sub_path   = "data"
          }
          volume_mount {
            name       = "data"
            mount_path = "/var/mail-state"
            sub_path   = "state"
          }
          volume_mount {
            name       = "data"
            mount_path = "/var/log/mail"
            sub_path   = "log"
          }
          volume_mount {
            name       = "var-run-dovecot"
            mount_path = "/var/run/dovecot"
          }
          # /tmp in memory: DMS's check-for-changes rewrites
          # /tmp/docker-mailserver-config-chksum.new every 2 s, 0.5 writes/s
          # on the node disk otherwise. The config files mounted below /tmp
          # land on top of it (containerd mounts parents first).
          volume_mount {
            name       = "tmp"
            mount_path = "/tmp"
          }
          # Brevo relay credentials. DMS reads this file into a texthash map and
          # sets the smtp_sasl_* settings for DEFAULT_RELAY_HOST itself, so no
          # postmap hook or postfix-main.cf lines are needed.
          volume_mount {
            name       = "postfix-secrets"
            mount_path = "/tmp/docker-mailserver/postfix-sasl-password.cf"
            sub_path   = "sasl_passwd"
            read_only  = true
          }
          port {
            name           = "smtp"
            container_port = 25
            protocol       = "TCP"
          }
          port {
            name           = "smtp-secure"
            container_port = 465
            protocol       = "TCP"
          }
          port {
            name           = "smtp-auth"
            container_port = 587
            protocol       = "TCP"
          }
          port {
            name           = "imap-secure"
            container_port = 993
            protocol       = "TCP"
          }
          # DMS's PROXY protocol listeners (PROXY_PROTOCOL_TRUSTED_NETWORKS):
          # Postfix 12525 (postscreen), 10465 (smtps), 10587 (submission),
          # Dovecot 10993 (imaps). All require PROXY v2 from OPNsense HAProxy.
          port {
            name           = "smtp-proxy"
            container_port = 12525
            protocol       = "TCP"
          }
          port {
            name           = "smtps-proxy"
            container_port = 10465
            protocol       = "TCP"
          }
          port {
            name           = "sub-proxy"
            container_port = 10587
            protocol       = "TCP"
          }
          port {
            name           = "imaps-proxy"
            container_port = 10993
            protocol       = "TCP"
          }
          env_from {
            config_map_ref {
              name = "mailserver.env.config"
            }
          }

          resources {
            # 16.0.1 (Debian 13, Dovecot 2.4) was OOMKilled three times at a
            # 512Mi limit during startup on 2026-10-12; 15.x peaked at 378Mi.
            requests = {
              cpu    = "25m"
              memory = "768Mi"
            }
            # +64Mi for the in-memory /tmp (its size_limit); it holds about
            # 60 KB.
            limits = {
              memory = "1600Mi"
            }
          }

          readiness_probe {
            tcp_socket {
              port = 25
            }
            initial_delay_seconds = 30
            period_seconds        = 10
          }

          # dms-healthcheck fails when a service DMS enabled is not RUNNING
          # (since DMS 18 a crashing service ends FATAL instead of restarting
          # forever). The port check catches a Dovecot that runs but hangs.
          liveness_probe {
            exec {
              command = ["bash", "-c", "dms-healthcheck && timeout 5 bash -c '</dev/tcp/127.0.0.1/993'"]
            }
            initial_delay_seconds = 60
            period_seconds        = 60
            timeout_seconds       = 15
          }
          # Up to 10 min to start; liveness waits for it. Liveness killed the
          # mailserver at 194-230 s, still in setup, on the 2026-12-26 and
          # 2026-12-30 cold starts.
          startup_probe {
            exec {
              command = ["bash", "-c", "dms-healthcheck && timeout 5 bash -c '</dev/tcp/127.0.0.1/993'"]
            }
            period_seconds    = 5
            timeout_seconds   = 15
            failure_threshold = 120
          }

        }
        # Recursive DNS for rspamd (see options.inc in mailserver.config).
        container {
          name              = "unbound"
          image             = "docker.io/klutchell/unbound:1.26.2"
          image_pull_policy = "IfNotPresent"
          args              = ["-d", "-p", "-c", "/etc/unbound-pod/unbound.conf"]
          volume_mount {
            name       = "config"
            mount_path = "/etc/unbound-pod/unbound.conf"
            sub_path   = "unbound.conf"
            read_only  = true
          }
          resources {
            requests = {
              cpu    = "5m"
              memory = "32Mi"
            }
            limits = {
              memory = "128Mi"
            }
          }
          liveness_probe {
            tcp_socket {
              port = 5335
            }
            initial_delay_seconds = 10
            period_seconds        = 30
          }
        }
        # The Loop: email-roundtrip and spam-retention (see module "loop").
        container {
          name = module.loop.container_name
          # job-runtime (images/job-runtime): python3 and requests baked in.
          image   = "ghcr.io/viktorbarzin/job-runtime:latest@sha256:ce4a7fd5cf90aa92e763bb6e134e3fb76a743281542f46efc2c02df560468a5d"
          command = module.loop.command
          # vmail, the owner of the Maildir files spam-retention deletes.
          security_context {
            run_as_user                = 5000
            run_as_group               = 5000
            allow_privilege_escalation = false
          }
          port {
            name           = module.loop.port.name
            container_port = module.loop.port.number
          }
          volume_mount {
            name       = module.loop.volume
            mount_path = module.loop.mount_path
            read_only  = true
          }
          volume_mount {
            name       = "loop-scripts"
            mount_path = "/scripts"
            read_only  = true
          }
          volume_mount {
            name       = "probe-secrets"
            mount_path = "/secrets/probe"
            read_only  = true
          }
          volume_mount {
            name       = "data"
            mount_path = "/var/mail"
            sub_path   = "data"
          }
          # The two jobs' 64Mi and 32Mi never run at once (:53 and :17;
          # a round trip takes at most about 6 min), +16Mi for supercronic.
          resources {
            requests = {
              cpu    = "10m"
              memory = "80Mi"
            }
            limits = {
              memory = "144Mi"
            }
          }
        }


        volume {
          name = "config"
          config_map {
            name = "mailserver.config"
          }
        }
        volume {
          name = "config-tls"
          secret {
            secret_name = var.tls_secret_name
          }
        }
        volume {
          name = "opendkim-key"
          secret {
            secret_name = kubernetes_manifest.opendkim_key.manifest.spec.target.name
          }
        }
        volume {
          name = "accounts"
          secret {
            secret_name = kubernetes_manifest.postfix_accounts.manifest.spec.target.name
          }
        }
        volume {
          name = "postfix-secrets"
          secret {
            secret_name = kubernetes_manifest.postfix_secrets.manifest.spec.target.name
          }
        }
        # Not optional: a pod started before ESO has written it waits.
        volume {
          name = "rspamd-redis"
          secret {
            secret_name = "mailserver-rspamd-redis"
          }
        }
        volume {
          name = "data"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim.data_encrypted.metadata[0].name
          }
          # iscsi {
          #   target_portal = "iscsi.viktorbarzin.lan:3260"
          #   iqn           = "iqn.2020-12.lan.viktorbarzin:storage:mailserver"
          #   lun           = 0
          #   fs_type       = "ext4"
          # }
        }
        # code-yiu Phase 1a
        volume {
          name = "var-run-dovecot"
          empty_dir {}
        }
        volume {
          name = "tmp"
          empty_dir {
            medium     = "Memory"
            size_limit = "64Mi"
          }
        }
        volume {
          name = module.loop.volume
          empty_dir {}
        }
        volume {
          name = "loop-scripts"
          config_map {
            name = kubernetes_config_map.loop_scripts.metadata[0].name
          }
        }
        volume {
          name = "probe-secrets"
          secret {
            secret_name = kubernetes_manifest.email_roundtrip_monitor_secrets.manifest.spec.target.name
          }
        }
        dns_config {
          option {
            name  = "ndots"
            value = "2"
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].spec[0].dns_config, # KYVERNO_LIFECYCLE_V1
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"],        # set by `kubectl rollout restart`
    ]
  }
}

resource "kubernetes_service" "mailserver" {
  # code-yiu Phase 6: downgraded from LoadBalancer (MetalLB 10.0.20.202,
  # ETP: Local) to ClusterIP on 2026-04-19. External mail now enters via
  # pfSense HAProxy → kubernetes_service.mailserver_proxy NodePort → alt
  # PROXY-speaking listeners. This Service exists only for intra-cluster
  # clients (Roundcube pod, the mailserver Loop's email-roundtrip task) that talk to
  # `mailserver.mailserver.svc.cluster.local:{25,465,587,993}` on the
  # stock (PROXY-free) container listeners.
  metadata {
    name      = "mailserver"
    namespace = kubernetes_namespace.mailserver.metadata[0].name

    labels = {
      app = "mailserver"
    }
  }

  spec {
    type = "ClusterIP"
    selector = {
      app = "mailserver"
    }

    port {
      name        = "smtp"
      protocol    = "TCP"
      port        = 25
      target_port = "smtp"
    }

    port {
      name        = "smtp-secure"
      protocol    = "TCP"
      port        = 465
      target_port = "smtp-secure"
    }

    port {
      name        = "smtp-auth"
      protocol    = "TCP"
      port        = 587
      target_port = "smtp-auth"
    }

    port {
      name        = "imap-secure"
      protocol    = "TCP"
      port        = 993
      target_port = "imap-secure"
    }
  }
}

# IPv6 mail entry (cluster dual-stack, 2026-11-03,
# docs/plans/2026-11-02-cluster-dual-stack.md phase 6). IPv6 clients reach
# mail.viktorbarzin.me, whose single AAAA is the Traefik VIP ::203 (it is also
# the Roundcube host); pfSense forwards ::203 ports 25/465/587/993 to this VIP,
# ::204. ETP Local keeps the client address, so these target the stock
# listeners (no PROXY protocol) and Postfix/Dovecot see the real client IPv6.
# Stock :25 runs the same postscreen as the :12525 PROXY listener. IPv4 mail is
# unchanged (pfSense HAProxy -> mailserver_proxy NodePorts).
resource "kubernetes_service" "mailserver_v6" {
  lifecycle {
    ignore_changes = [metadata[0].annotations["metallb.io/ip-allocated-from-pool"]]
  }
  metadata {
    name      = "mailserver-v6"
    namespace = kubernetes_namespace.mailserver.metadata[0].name
    labels = {
      app = "mailserver"
    }
    annotations = {
      "metallb.io/loadBalancerIPs" = "2001:470:5a7f:20::204"
    }
  }

  spec {
    type                    = "LoadBalancer"
    ip_families             = ["IPv6"]
    ip_family_policy        = "SingleStack"
    external_traffic_policy = "Local"
    selector = {
      app = "mailserver"
    }

    port {
      name        = "smtp"
      protocol    = "TCP"
      port        = 25
      target_port = "smtp"
    }

    port {
      name        = "smtp-secure"
      protocol    = "TCP"
      port        = 465
      target_port = "smtp-secure"
    }

    port {
      name        = "smtp-auth"
      protocol    = "TCP"
      port        = 587
      target_port = "smtp-auth"
    }

    port {
      name        = "imap-secure"
      protocol    = "TCP"
      port        = 993
      target_port = "imap-secure"
    }
  }
}

# The `mailserver-metrics` ClusterIP Service (formerly split from the
# main LB in code-izl) was retired in code-1ik when the Dovecot
# exporter was removed — the exporter spoke the pre-Dovecot-2.3
# old_stats protocol which docker-mailserver 15.0.0 no longer
# emits, so the scrape was a no-op. If a working exporter is ever
# re-introduced, add back: ClusterIP Service exposing port 9166
# with selector app=mailserver.

# NodePort Service for OPNsense HAProxy backend connections.
# External SMTP flow:
#   Client → OPNsense WAN:25 → HAProxy (send-proxy-v2) → k8s-node:30125
#   (NodePort targeting DMS's PROXY listener :12525) → pod postscreen with
#   PROXY v2 parsing → real client IP in maillog.
# externalTrafficPolicy Local keeps the source address, so the pod sees
# OPNsense (10.0.20.1) for HAProxy traffic and the real address for anyone
# else who reaches a NodePort. PROXY_PROTOCOL_TRUSTED_NETWORKS then trusts
# only 10.0.20.1: LAN devices and pods cannot forge a client IP (a forged
# 127.0.0.1 used to skip rspamd). Only the node running the pod answers, so
# HAProxy's checks (the *-check ports below) mark the other nodes down, and
# every schedulable node must be in the OPNsense pools
# (playbooks/files/opnsense/haproxy.yml).
# Internal flow (Roundcube, probe) stays on the mailserver ClusterIP Service
# hitting container :25 without PROXY — unchanged.
resource "kubernetes_service" "mailserver_proxy" {
  metadata {
    name      = "mailserver-proxy"
    namespace = kubernetes_namespace.mailserver.metadata[0].name
    labels = {
      app = "mailserver"
    }
  }
  spec {
    type                    = "NodePort"
    external_traffic_policy = "Local"
    selector = {
      app = "mailserver"
    }
    port {
      name        = "smtp-proxy"
      protocol    = "TCP"
      port        = 25
      target_port = 12525
      node_port   = 30125
    }
    port {
      name        = "smtps-proxy"
      protocol    = "TCP"
      port        = 465
      target_port = 10465
      node_port   = 30126
    }
    port {
      name        = "sub-proxy"
      protocol    = "TCP"
      port        = 587
      target_port = 10587
      node_port   = 30127
    }
    port {
      name        = "imaps-proxy"
      protocol    = "TCP"
      port        = 993
      target_port = 10993
      node_port   = 30128
    }
    # Dedicated non-PROXY healthcheck NodePorts. HAProxy on pfSense uses
    # `option smtpchk` against these stock pod ports (25/465/587, no PROXY)
    # so health probes don't hit the smtpd_peer_hostaddr_to_sockaddr fatal
    # that fires on PROXY-v2 LOCAL/AF_UNSPEC frames sent during checks. The
    # data path (30125-30128 → 2525/4465/5587/10993) still gets PROXY v2 for
    # real client IP visibility — only the healthcheck path is split off.
    # See infra/scripts/pfsense-haproxy-bootstrap.php (`check port` directive)
    # and docs/runbooks/mailserver-opnsense-haproxy.md.
    port {
      name        = "smtp-check"
      protocol    = "TCP"
      port        = 2500
      target_port = 25
      node_port   = 30145
    }
    port {
      name        = "smtps-check"
      protocol    = "TCP"
      port        = 4650
      target_port = 465
      node_port   = 30146
    }
    port {
      name        = "sub-check"
      protocol    = "TCP"
      port        = 5870
      target_port = 587
      node_port   = 30147
    }
  }
}

# =============================================================================
# Mailserver Loop (ADR-0069, docs/agents/loops.md): two periodic tasks run on
# supercronic in the `loop` container of the mailserver pod, so no pod starts
# per run. The scripts live in extra/loop/ and are mounted from a ConfigMap
# without subPath, so a script change needs no pod restart; a schedule change
# rolls the pod.
#
# email-roundtrip (hourly at :53; was */20 before 2026-12-27, Viktor, R730
# disk-operations plan): sends a probe via Brevo to smoke-test@ (catch-all ->
# spam@), finds it over IMAP through the mailserver Service, pushes
# email_roundtrip_* to the Pushgateway under job="email-roundtrip-monitor"
# (EmailRoundtrip* alerts) and pings Uptime Kuma's push monitor "Email
# Roundtrip E2E", which expects a push every 2 h (stacks/uptime-kuma).
#
# spam-retention (every 4 h at :17, code-oy4): the @viktorbarzin.me catch-all
# routes to spam@viktorbarzin.me. Unbounded growth (~43 MiB baseline on
# 2026-04-18, 519 messages, top sender tldrnewsletter.com = 138 msgs /
# 8.2 MiB) makes it painful to triage. Profile (2026-04-18):
#   - 502/519 messages older than 14 days (97 %)
#   - 342/519 carry List-Unsubscribe:     (66 %)
#   -  21/519 carry Precedence: bulk      ( 4 %)
#   - 177/519 carry neither marker (= human-ish, 34 %)
# Strategy (user-signed-off 2026-04-18, do NOT blind-age-expunge):
#   - Messages older than 14 days carrying List-Unsubscribe OR
#     Precedence: bulk|list|junk OR Auto-Submitted: auto-* -> DELETE
#   - Messages older than 90 days with no automated-sender marker
#     -> DELETE (long-tail human forwards)
#   - Everything else -> KEEP
# The Maildir is on the pod's RWO volume, which the Loop container mounts
# itself, so the task needs no kubectl exec and no RBAC.
# =============================================================================
module "loop" {
  source = "../../../../modules/kubernetes/loop"
  tasks = {
    email-roundtrip = {
      schedule = "53 * * * *"
      command  = "python3 -u /scripts/email_roundtrip.py"
    }
    spam-retention = {
      schedule = "17 */4 * * *"
      command  = "python3 -u /scripts/spam_retention.py"
    }
  }
}

resource "kubernetes_config_map" "loop_scripts" {
  metadata {
    name      = "mailserver-loop-scripts"
    namespace = kubernetes_namespace.mailserver.metadata[0].name
  }
  data = {
    "email_roundtrip.py" = file("${path.module}/extra/loop/email_roundtrip.py")
    "spam_retention.py"  = file("${path.module}/extra/loop/spam_retention.py")
  }
}

# ExternalSecret syncing the probe's Vault inputs into a K8s Secret, so no
# pod spec carries the Brevo API key or the IMAP password. The two upstream
# Vault entries both wrap the effective secret:
#   - secret/viktor  → brevo_api_key     = base64(JSON({"api_key": "..."}))
#   - secret/platform → mailserver_accounts = JSON({"spam@viktorbarzin.me": "<pw>", ...})
# ESO's `target.template` (engineVersion v2) runs sprig on the raw remote
# values so the rendered K8s Secret contains ONLY the two values the probe
# needs, under the keys `BREVO_API_KEY` and `EMAIL_MONITOR_IMAP_PASSWORD`.
# The Loop container mounts it as files at /secrets/probe.
resource "kubernetes_manifest" "email_roundtrip_monitor_secrets" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "mailserver-probe-secrets"
      namespace = kubernetes_namespace.mailserver.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "mailserver-probe-secrets"
        template = {
          engineVersion = "v2"
          data = {
            BREVO_API_KEY               = "{{ .brevo_api_key_wrapped | b64dec | fromJson | dig \"api_key\" \"\" }}"
            EMAIL_MONITOR_IMAP_PASSWORD = "{{ .mailserver_accounts | fromJson | dig \"spam@viktorbarzin.me\" \"\" }}"
          }
        }
      }
      data = [
        {
          secretKey = "brevo_api_key_wrapped"
          remoteRef = {
            key      = "viktor"
            property = "brevo_api_key"
          }
        },
        {
          secretKey = "mailserver_accounts"
          remoteRef = {
            key      = "platform"
            property = "mailserver_accounts"
          }
        },
      ]
    }
  }
}

# =============================================================================
# Mailserver Backup — Daily rsync of maildirs and mail-state
# Pattern mirrors vaultwarden-backup (pod_affinity for RWO co-location, /backup
# write to NFS, Pushgateway metrics). Runs at 03:00 to avoid overlap with
# mysql-backup (00:30), vaultwarden-backup (*/6h), email-roundtrip (hourly at :53).
# Total loss of this PVC = all maildirs + DKIM keys gone; regenerating DKIM
# requires DNS changes, hence backup is critical.
# =============================================================================
module "nfs_mailserver_backup_host" {
  source             = "../../../../modules/kubernetes/nfs_volume"
  name               = "mailserver-backup-host"
  namespace          = kubernetes_namespace.mailserver.metadata[0].name
  nfs_server         = var.nfs_server
  nfs_path           = "/srv/nfs/mailserver-backup"
  storage_class_name = "nfs-pve"
}

resource "kubernetes_cron_job_v1" "mailserver-backup" {
  metadata {
    name      = "mailserver-backup"
    namespace = kubernetes_namespace.mailserver.metadata[0].name
    # Run by the Proxmox host's nightly-chain (scripts/nightly-chain.sh), not by
    # this schedule: "daily" means every night.
    annotations = {
      "backup.viktorbarzin.me/nightly-chain" = "daily"
    }
  }
  spec {
    concurrency_policy        = "Replace"
    failed_jobs_history_limit = 5
    schedule                  = "0 3 * * *"
    # Suspended since 2026-11-10: nightly-chain starts this with
    # `kubectl create job --from=cronjob/...` after the night's drains and
    # before nfs-mirror copies /srv/nfs, which still updates
    # lastSuccessfulTime for the *BackupStale alerts. The schedule is kept
    # only as documentation of the old time.
    suspend                       = true
    starting_deadline_seconds     = 10
    successful_jobs_history_limit = 10
    job_template {
      metadata {}
      spec {
        backoff_limit              = 3
        ttl_seconds_after_finished = 10
        template {
          metadata {}
          spec {
            priority_class_name = var.restart_group.class
            # RWO co-location: backup pod must land on the same node as the
            # mailserver pod because mailserver-data-encrypted is ReadWriteOnce.
            affinity {
              pod_affinity {
                required_during_scheduling_ignored_during_execution {
                  label_selector {
                    match_labels = {
                      app = "mailserver"
                    }
                  }
                  topology_key = "kubernetes.io/hostname"
                }
              }
            }
            container {
              name  = "mailserver-backup"
              image = "docker.io/library/alpine:3.25"
              command = ["/bin/sh", "-c", <<-EOT
                set -euxo pipefail
                apk add --no-cache rsync
                _t0=$(date +%s)
                _rb0=$(awk '/^read_bytes/{print $2}' /proc/$$/io 2>/dev/null || echo 0)
                _wb0=$(awk '/^write_bytes/{print $2}' /proc/$$/io 2>/dev/null || echo 0)

                week=$(date +"%Y-%W")
                prev_week=$(date -d @$(( $(date +%s) - 604800 )) +"%Y-%W")
                dst=/backup/$week
                mkdir -p "$dst"

                # Use --link-dest against previous week for space-efficient
                # incrementals (unchanged files are hardlinked, not re-copied).
                link_dest_arg=""
                if [ -n "$prev_week" ] && [ -d "/backup/$prev_week" ]; then
                  link_dest_arg="--link-dest=/backup/$prev_week"
                fi

                # Mailserver data layout (from deployment subPath mounts):
                #   /var/mail       -> data (maildirs)
                #   /var/mail-state -> state (postfix, dovecot, rspamd, dkim keys)
                #   /var/log/mail   -> log, not copied since 2026-12-30: the
                #   mail logs are in Loki ({namespace="mailserver"}, 26 weeks),
                #   and the growing files were copied whole every night.
                # Each source gets its own folder, named after its subPath. Until
                # 2026-12-12 the name was basename "$src", so /var/mail and
                # /var/log/mail both went to "mail" and the log copy, with
                # --delete, wiped the maildir copy every night.
                for pair in data:/var/mail state:/var/mail-state; do
                  name=$${pair%%:*}
                  src=$${pair#*:}
                  [ -d "$src" ] || { echo "SKIP missing $src"; continue; }
                  rsync -aH --delete $${link_dest_arg:+$link_dest_arg/$name} "$src/" "$dst/$name/"
                done

                # Rotate — keep 8 weekly snapshots (~2 months)
                find /backup -maxdepth 1 -mindepth 1 -type d -regex '.*/[0-9][0-9]*-[0-9][0-9]*$' | sort | head -n -8 | xargs -r rm -rf

                _dur=$(($(date +%s) - _t0))
                _rb1=$(awk '/^read_bytes/{print $2}' /proc/$$/io 2>/dev/null || echo 0)
                _wb1=$(awk '/^write_bytes/{print $2}' /proc/$$/io 2>/dev/null || echo 0)
                echo "=== Backup IO Stats ==="
                echo "duration: $${_dur}s"
                echo "read:    $(( (_rb1 - _rb0) / 1048576 )) MiB"
                echo "written: $(( (_wb1 - _wb0) / 1048576 )) MiB"
                echo "output:  $(du -sh "$dst" | awk '{print $1}')"

                _out_bytes=$(du -sb "$dst" | awk '{print $1}')
                wget -qO- --post-data "backup_duration_seconds $${_dur}
                backup_read_bytes $(( _rb1 - _rb0 ))
                backup_written_bytes $(( _wb1 - _wb0 ))
                backup_output_bytes $${_out_bytes}
                backup_last_success_timestamp $(date +%s)
                " "http://prometheus-prometheus-pushgateway.monitoring:9091/metrics/job/mailserver-backup" || true
              EOT
              ]
              volume_mount {
                name       = "data"
                mount_path = "/var/mail"
                sub_path   = "data"
                read_only  = true
              }
              volume_mount {
                name       = "data"
                mount_path = "/var/mail-state"
                sub_path   = "state"
                read_only  = true
              }
              volume_mount {
                name       = "backup"
                mount_path = "/backup"
              }
            }
            volume {
              name = "data"
              persistent_volume_claim {
                claim_name = kubernetes_persistent_volume_claim.data_encrypted.metadata[0].name
                read_only  = true
              }
            }
            volume {
              name = "backup"
              persistent_volume_claim {
                claim_name = module.nfs_mailserver_backup_host.claim_name
              }
            }
            dns_config {
              option {
                name  = "ndots"
                value = "2"
              }
            }
          }
        }
      }
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ignore_changes = [spec[0].job_template[0].spec[0].template[0].spec[0].dns_config]
  }
}

