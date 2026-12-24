variable "tls_secret_name" {}
variable "tier" { type = string }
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
    labels = {
      tier            = var.tier
      "restart-group" = "2-must-have"
    }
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
    ENABLE_RSPAMD_REDIS = "0"
    RSPAMD_LEARN        = "1"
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
    FETCHMAIL_POLL                         = "120"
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

    # Per-user Dovecot sieve for the paperless-ngx ingest mailbox: DMS installs
    # any /tmp/docker-mailserver/<login>.dovecot.sieve at startup. ConfigMap
    # keys can't contain '@', so the key is sanitized ("-at-") and the
    # volume_mount below restores the real filename.
    "docs-at-viktorbarzin.me.dovecot.sieve" = file("${path.module}/extra/docs-at-viktorbarzin.me.dovecot.sieve")
    # me@ files the NAS's own UPS emails into Archive as read, so a few-second
    # transfer does not notify; Alertmanager's UPSOnBatteryEmail covers real
    # outages (2026-11-10).
    "me-at-viktorbarzin.me.dovecot.sieve" = file("${path.module}/extra/me-at-viktorbarzin.me.dovecot.sieve")

    KeyTable     = "mail._domainkey.viktorbarzin.me viktorbarzin.me:mail:/etc/opendkim/keys/viktorbarzin.me-mail.key\n"
    SigningTable = "*@viktorbarzin.me mail._domainkey.viktorbarzin.me\n"
    TrustedHosts = "127.0.0.1\nlocalhost\n"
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
    "composites.conf"   = <<-EOF
    BRAND_DISPLAY_SPOOF {
      expression = "BRAND_IN_FROM_NAME & !BRAND_OWN_DOMAIN";
      score = 10.0;
      policy = "leave";
      description = "Display name names a brand, From domain is not the brand's";
    }
    EOF
    "brand_names.map"   = file("${path.module}/extra/rspamd/brand_names.map")
    "brand_domains.map" = file("${path.module}/extra/rspamd/brand_domains.map")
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
    "dovecot.cf"  = <<-EOF
    mail_max_userip_connections = 50
    # Throttle IMAP auth brute-force. CrowdSec handles the network-level
    # ban, this adds defense in depth at the auth layer — each failed
    # attempt waits 5s before responding, stretching a 1000-password
    # dictionary attack from <1s to ~85min. Addresses code-9mi.
    auth_failure_delay = 5s

    # code-yiu Phase 5: alt IMAPS listener on :10993 that REQUIRES the
    # HAProxy PROXY v2 wire format. pfSense HAProxy injects the header
    # on backend connects via k8s-node:30128 → kube-proxy → pod :10993.
    # Real client IP recovered from header despite kube-proxy SNAT.
    # The stock :993 listener stays PROXY-free for internal clients
    # (Roundcube, email-roundtrip-monitor) on the mailserver ClusterIP.
    # haproxy_trusted_networks = source IPs allowed to *send* PROXY v2.
    # Post kube-proxy SNAT the source is the k8s node IP (10.0.20.101-104);
    # allow-list the whole VLAN 20 node subnet.
    haproxy_trusted_networks = 10.0.20.0/24
    service imap-login {
      inet_listener imaps_proxy {
        port = 10993
        ssl = yes
        haproxy = yes
      }
    }
    EOF
    fail2ban_conf = <<-EOF
    [DEFAULT]

    #logtarget = /var/log/fail2ban.log
    logtarget = SYSOUT
    EOF
  }
}

# code-yiu Phase 1a: user-patches.sh appends alt PROXY-speaking listeners to
# Postfix master.cf at container startup. docker-mailserver runs
# /tmp/docker-mailserver/user-patches.sh after initial config generation, so
# our append lands on every fresh pod. Idempotent guard prevents double-append
# on in-place container restarts. Dovecot extensions are in the dovecot.cf
# ConfigMap entry (no patches.sh entry needed).
resource "kubernetes_config_map" "mailserver_user_patches" {
  metadata {
    name      = "mailserver-user-patches"
    namespace = kubernetes_namespace.mailserver.metadata[0].name
    labels = {
      app = "mailserver"
    }
    annotations = {
      "reloader.stakater.com/match" = "true"
    }
  }

  data = {
    "user-patches.sh" = <<-EOT
      #!/bin/bash
      # code-yiu Phase 5: append PROXY-speaking alt listeners to Postfix master.cf:
      #   :2525  postscreen (alt :25)   — injected with PROXY v2 by pfSense HAProxy
      #   :4465  smtpd (alt :465 SMTPS) — ditto, wrappermode TLS
      #   :5587  smtpd (alt :587 submission) — ditto
      # Stock :25/:465/:587 stay in parallel (no PROXY required) so internal
      # Roundcube/probe traffic on mailserver.svc ClusterIP keeps working.
      # Dovecot alt IMAPS listener on :10993 is configured via dovecot.cf
      # (not here) because that's a Dovecot config, not a Postfix master.cf.
      set -euxo pipefail
      MASTER_CF=/etc/postfix/master.cf
      SENTINEL='# code-yiu:alt-proxy'
      if ! grep -qF "$SENTINEL" "$MASTER_CF"; then
        cat >> "$MASTER_CF" <<'PFXEOF'

      # code-yiu:alt-proxy — PROXY-speaking alt listeners for pfSense HAProxy backend pool.
      # Mirrors stock docker-mailserver submission/submissions options (incl. SASL via
      # Dovecot's /dev/shm/sasl-auth.sock) but with PROXY v2 upstream. chroot=n so the
      # SASL path is readable from the smtpd process (sockets live outside /var/spool).
      2525      inet  n       -       n       -       1       postscreen
        -o syslog_name=postfix/smtpd-proxy25
        -o postscreen_upstream_proxy_protocol=haproxy
        -o postscreen_upstream_proxy_timeout=5s
      4465      inet  n       -       n       -       -       smtpd
        -o syslog_name=postfix/smtpd-proxy465
        -o smtpd_tls_wrappermode=yes
        -o smtpd_sasl_auth_enable=yes
        -o smtpd_sasl_type=dovecot
        -o smtpd_tls_auth_only=yes
        -o smtpd_reject_unlisted_recipient=no
        -o smtpd_sasl_authenticated_header=yes
        -o smtpd_client_restrictions=permit_sasl_authenticated,reject
        -o smtpd_relay_restrictions=permit_sasl_authenticated,reject
        -o smtpd_sender_restrictions=$mua_sender_restrictions
        -o smtpd_discard_ehlo_keywords=
        -o milter_macro_daemon_name=ORIGINATING
        -o cleanup_service_name=sender-cleanup
        -o smtpd_upstream_proxy_protocol=haproxy
        -o smtpd_upstream_proxy_timeout=5s
      5587      inet  n       -       n       -       -       smtpd
        -o syslog_name=postfix/smtpd-proxy587
        -o smtpd_tls_security_level=encrypt
        -o smtpd_sasl_auth_enable=yes
        -o smtpd_sasl_type=dovecot
        -o smtpd_tls_auth_only=yes
        -o smtpd_reject_unlisted_recipient=no
        -o smtpd_sasl_authenticated_header=yes
        -o smtpd_client_restrictions=permit_sasl_authenticated,reject
        -o smtpd_relay_restrictions=permit_sasl_authenticated,reject
        -o smtpd_sender_restrictions=$mua_sender_restrictions
        -o smtpd_discard_ehlo_keywords=
        -o milter_macro_daemon_name=ORIGINATING
        -o cleanup_service_name=sender-cleanup
        -o smtpd_upstream_proxy_protocol=haproxy
        -o smtpd_upstream_proxy_timeout=5s
      PFXEOF
      fi

      # ADR-0019 backup-mx drain: policyd-spf evaluates SPF against the
      # CONNECTING IP, which for drained mail is the WireGuard tunnel IP
      # 10.3.2.10 — any strict-SPF (-all) sender domain gets 550'd at RCPT
      # and the mail is silently lost (mx2 cannot deliver a DSN). Skip the
      # tunnel IP; SPF for drained mail is evaluated by rspamd against the
      # ORIGINAL client IP via external_relay. Found empirically 2026-07-08
      # (a -all test sender bounced on the drain).
      SPF_CONF=/etc/postfix-policyd-spf-python/policyd-spf.conf
      if ! grep -q '10.3.2.10' "$SPF_CONF"; then
        sed -i 's|^skip_addresses = .*|&,10.3.2.10/32|' "$SPF_CONF"
      fi
    EOT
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
        container {
          name              = "docker-mailserver"
          image             = "mailserver/docker-mailserver:17.0.0"
          image_pull_policy = "IfNotPresent"
          # NET_ADMIN was originally required by docker-mailserver's
          # Fail2ban (iptables ban actions). Fail2ban is DISABLED in this
          # stack (ENABLE_FAIL2BAN=0, see above) — CrowdSec owns the
          # brute-force policy. The capability is therefore unnecessary.
          # Dropping it 2026-04-19 (code-4mu). If mail flow regresses,
          # `kubectl logs -n mailserver -l app=mailserver -c docker-mailserver`
          # will show permission-denied errors — revert if observed.
          security_context {}

          lifecycle {
            post_start {
              exec {
                command = [
                  "postmap",
                  "/etc/postfix/sasl/passwd"
                  # "/bin/sh",
                  # "-c",
                  # "cp -f /tmp/user-patches.sh /tmp/docker-mailserver/user-patches.sh && chown root:root /var/log/mail && chmod 755 /var/log/mail",
                ]
              }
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
            mount_path = "/tmp/docker-mailserver/fetchmail.cf"
            sub_path   = "fetchmail.cf"
            read_only  = true
          }
          volume_mount {
            name       = "config"
            mount_path = "/tmp/docker-mailserver/dovecot.cf"
            sub_path   = "dovecot.cf"
            read_only  = true
          }
          # volume_mount {
          #   name       = "user-patches"
          #   mount_path = "/tmp/user-patches.sh"
          #   sub_path   = "user-patches.sh"
          #   read_only  = true
          # }
          volume_mount {
            name       = "config"
            mount_path = "/tmp/docker-mailserver/opendkim/SigningTable"
            sub_path   = "SigningTable"
            read_only  = true
          }
          volume_mount {
            name       = "config"
            mount_path = "/tmp/docker-mailserver/opendkim/KeyTable"
            sub_path   = "KeyTable"
            read_only  = true
          }
          volume_mount {
            name       = "config"
            mount_path = "/tmp/docker-mailserver/opendkim/TrustedHosts"
            sub_path   = "TrustedHosts"
            read_only  = true
          }
          volume_mount {
            name       = "opendkim-key"
            mount_path = "/tmp/docker-mailserver/opendkim/keys"
            read_only  = true
          }
          volume_mount {
            name       = "opendkim-key"
            mount_path = "/tmp/docker-mailserver/rspamd/dkim/viktorbarzin.me/mail.private"
            sub_path   = "viktorbarzin.me-mail.key"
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
            for_each = ["multimap.conf", "composites.conf", "settings.conf", "brand_names.map", "brand_domains.map"]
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
          volume_mount {
            name       = "postfix-secrets"
            mount_path = "/etc/postfix/sasl/passwd"
            sub_path   = "sasl_passwd"
            read_only  = true
          }
          volume_mount {
            name       = "config"
            mount_path = "/etc/fail2ban/fail2ban.local"
            sub_path   = "fail2ban_conf"
            read_only  = true
          }
          # code-yiu Phase 1a: user-patches.sh runs at container startup to
          # append PROXY-speaking listeners to master.cf (see
          # kubernetes_config_map.mailserver_user_patches).
          volume_mount {
            name       = "user-patches"
            mount_path = "/tmp/docker-mailserver/user-patches.sh"
            sub_path   = "user-patches.sh"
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
          # code-yiu Phase 5: alt PROXY-speaking listeners.
          # Postfix: 2525 (postscreen), 4465 (smtps), 5587 (submission).
          # Dovecot: 10993 (imaps). All require PROXY v2 from pfSense HAProxy.
          port {
            name           = "smtp-proxy"
            container_port = 2525
            protocol       = "TCP"
          }
          port {
            name           = "smtps-proxy"
            container_port = 4465
            protocol       = "TCP"
          }
          port {
            name           = "sub-proxy"
            container_port = 5587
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
            limits = {
              memory = "1536Mi"
            }
          }

          readiness_probe {
            tcp_socket {
              port = 25
            }
            initial_delay_seconds = 30
            period_seconds        = 10
          }

          liveness_probe {
            tcp_socket {
              port = 993
            }
            initial_delay_seconds = 60
            period_seconds        = 60
            timeout_seconds       = 15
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
          name = "user-patches"
          config_map {
            name         = kubernetes_config_map.mailserver_user_patches.metadata[0].name
            default_mode = "0755"
          }
        }
        volume {
          name = "var-run-dovecot"
          empty_dir {}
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
  # clients (Roundcube pod, email-roundtrip-monitor CronJob) that talk to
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
# Stock :25 runs the same postscreen as the :2525 PROXY listener. IPv4 mail is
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

# code-yiu Phase 1a: NodePort Service for pfSense HAProxy backend connections.
# External SMTP flow post-cutover:
#   Client → pfSense WAN:25 → pfSense HAProxy → k8s-node:30125 (NodePort
#   targeting container :2525 on any node, ETP: Cluster) → pod postscreen
#   with PROXY v2 parsing → real client IP in maillog.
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
    external_traffic_policy = "Cluster"
    selector = {
      app = "mailserver"
    }
    port {
      name        = "smtp-proxy"
      protocol    = "TCP"
      port        = 25
      target_port = 2525
      node_port   = 30125
    }
    port {
      name        = "smtps-proxy"
      protocol    = "TCP"
      port        = 465
      target_port = 4465
      node_port   = 30126
    }
    port {
      name        = "sub-proxy"
      protocol    = "TCP"
      port        = 587
      target_port = 5587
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
# E2E Email Roundtrip Monitor
# Sends test email via Brevo API, verifies delivery via IMAP, pushes metrics
# =============================================================================
# ExternalSecret syncing the probe's Vault inputs into a K8s Secret, so
# `kubectl describe cronjob email-roundtrip-monitor` no longer leaks the
# Brevo API key and IMAP password via `env[].value`. The two upstream Vault
# entries both wrap the effective secret:
#   - secret/viktor  → brevo_api_key     = base64(JSON({"api_key": "..."}))
#   - secret/platform → mailserver_accounts = JSON({"spam@viktorbarzin.me": "<pw>", ...})
# ESO's `target.template` (engineVersion v2) runs sprig on the raw remote
# values so the rendered K8s Secret contains ONLY the two env vars the probe
# actually needs, under the exact keys `BREVO_API_KEY` and
# `EMAIL_MONITOR_IMAP_PASSWORD` so the CronJob can consume them via a single
# `env_from { secret_ref {} }` block.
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

resource "kubernetes_cron_job_v1" "email_roundtrip_monitor" {
  metadata {
    name      = "email-roundtrip-monitor"
    namespace = kubernetes_namespace.mailserver.metadata[0].name
  }
  spec {
    concurrency_policy            = "Replace"
    failed_jobs_history_limit     = 3
    successful_jobs_history_limit = 3
    schedule                      = "*/20 * * * *"
    job_template {
      metadata {}
      spec {
        backoff_limit              = 1
        ttl_seconds_after_finished = 300
        template {
          metadata {}
          spec {
            container {
              name = "email-roundtrip"
              # job-runtime (images/job-runtime) has the tools baked in, so the pod does not install them on every run.
              image             = "ghcr.io/viktorbarzin/job-runtime:latest"
              image_pull_policy = "Always"
              command = ["/bin/sh", "-c", <<-EOT
                python3 -c '
import requests, imaplib, email, time, os, uuid, sys, ssl, json

BREVO_API_KEY = os.environ["BREVO_API_KEY"]
IMAP_USER = "spam@viktorbarzin.me"
IMAP_PASS = os.environ["EMAIL_MONITOR_IMAP_PASSWORD"]
IMAP_HOST = "mailserver.mailserver.svc.cluster.local"
PUSHGATEWAY = "http://prometheus-prometheus-pushgateway.monitoring:9091/metrics/job/email-roundtrip-monitor"
DOMAIN = "viktorbarzin.me"

marker = f"e2e-probe-{uuid.uuid4().hex[:12]}"
subject = f"[E2E Monitor] {marker}"
recipient = f"smoke-test@{DOMAIN}"
start = time.time()
success = 0
duration = 0

try:
    # Step 0: Defensive unblock. Brevo permanently blocks a recipient after a
    # single hardBounce — once blocked, every subsequent /smtp/email request
    # returns 201 but the message is silently dropped (event=blocked).
    # Single transient pod outage → permanent probe outage. Idempotent: 204 if
    # the recipient was blocked, 404 if not blocked — both are fine.
    # NOTE: this script is wrapped in shell single quotes (see the python3 -c
    # invocation above). Do NOT use apostrophes anywhere here, including in
    # comments — a stray apostrophe terminates the shell string and Python
    # only sees the prefix, raising IndentationError on this try block.
    try:
        unblock = requests.delete(
            f"https://api.brevo.com/v3/smtp/blockedContacts/{recipient}",
            headers={"api-key": BREVO_API_KEY, "Accept": "application/json"},
            timeout=10,
        )
        if unblock.status_code == 204:
            print(f"WARN: {recipient} was blocked at Brevo, unblocked")
    except Exception as ue:
        print(f"Unblock attempt failed (non-critical): {ue}")

    # Step 1: Send via Brevo Transactional Email API to smoke-test@ (hits catch-all -> spam@)
    resp = requests.post(
        "https://api.brevo.com/v3/smtp/email",
        headers={
            "api-key": BREVO_API_KEY,
            "Content-Type": "application/json",
            "Accept": "application/json",
        },
        json={
            "sender": {"name": "Monitoring", "email": f"monitoring@{DOMAIN}"},
            "to": [{"email": recipient}],
            "subject": subject,
            "textContent": f"E2E email monitoring probe {marker}. Auto-generated, will be deleted.",
        },
        timeout=30,
    )
    resp.raise_for_status()
    print(f"Sent test email via Brevo: {resp.status_code} marker={marker}")

    # Step 2: Wait for delivery, retry IMAP up to 5 min (15 x 20s)
    ctx = ssl.create_default_context()
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    found = False
    for attempt in range(15):
        time.sleep(20)
        try:
            imap = imaplib.IMAP4_SSL(IMAP_HOST, 993, ssl_context=ctx, timeout=10)
            imap.login(IMAP_USER, IMAP_PASS)
            imap.select("INBOX")
            _, msg_ids = imap.search(None, "SUBJECT", marker)
            if msg_ids[0]:
                found = True
                print(f"Found test email after {attempt+1} attempts")
            # Delete ALL e2e probe emails (current + any leftovers from previous runs)
            if found:
                try:
                    _, all_e2e = imap.search(None, "SUBJECT", "e2e-probe")
                    if all_e2e[0]:
                        e2e_ids = all_e2e[0].split()
                        for mid in e2e_ids:
                            imap.store(mid, "+FLAGS", "(\\Deleted)")
                        imap.expunge()
                        print(f"Deleted {len(e2e_ids)} e2e probe email(s)")
                except Exception as de:
                    print(f"Delete failed (non-critical): {de}")
            imap.logout()
            if found:
                break
        except Exception as e:
            print(f"IMAP attempt {attempt+1} failed: {e}")

    duration = time.time() - start
    if found:
        success = 1
        print(f"Round-trip SUCCESS in {duration:.1f}s")
    else:
        print(f"Round-trip FAILED - email not found after {duration:.1f}s")

except Exception as e:
    duration = time.time() - start
    print(f"ERROR: {e}")

# Push metrics to Pushgateway. On failure we omit email_roundtrip_last_success_timestamp
# and POST (not PUT) so the prior successful timestamp is preserved — otherwise pushing 0
# makes EmailRoundtripStale fire immediately alongside EmailRoundtripFailing.
metric_lines = [
    "# HELP email_roundtrip_success Whether the last e2e email probe succeeded",
    "# TYPE email_roundtrip_success gauge",
    f"email_roundtrip_success {success}",
    "# HELP email_roundtrip_duration_seconds Duration of the last e2e email probe",
    "# TYPE email_roundtrip_duration_seconds gauge",
    f"email_roundtrip_duration_seconds {duration:.2f}",
]
if success:
    metric_lines += [
        "# HELP email_roundtrip_last_success_timestamp Unix timestamp of last successful probe",
        "# TYPE email_roundtrip_last_success_timestamp gauge",
        f"email_roundtrip_last_success_timestamp {int(time.time())}",
    ]
metrics = "\n".join(metric_lines) + "\n"
UPTIME_KUMA_URL = "http://uptime-kuma.uptime-kuma.svc.cluster.local/api/push/hLtyRKgeZO?status=up&msg=OK&ping=" + str(int(duration))

def push_with_retry(label, func, url):
    # 3 attempts with exponential backoff (1s, 2s, 4s). Returns True on success, False otherwise.
    # Final failure logs ERROR with URL + status code (or exception) so the pod log surfaces the drop.
    last_status = None
    last_exc = None
    for attempt in range(3):
        try:
            resp = func()
            last_status = resp.status_code
            if 200 <= resp.status_code < 300:
                print(f"Pushed to {label} (attempt {attempt+1}, status {resp.status_code})")
                return True
            last_exc = None
        except Exception as e:
            last_exc = e
            last_status = None
        if attempt < 2:
            time.sleep(2 ** attempt)
    detail = f"status={last_status}" if last_exc is None else f"exception={last_exc!r}"
    print(f"ERROR: Failed to push to {label} after 3 attempts: url={url} {detail}", file=sys.stderr)
    return False

pushgateway_ok = push_with_retry(
    "Pushgateway",
    lambda: requests.post(PUSHGATEWAY, data=metrics, timeout=10),
    PUSHGATEWAY,
)

# Push to Uptime Kuma on success
uptime_kuma_ok = True
if success:
    uptime_kuma_ok = push_with_retry(
        "Uptime Kuma",
        lambda: requests.get(UPTIME_KUMA_URL, timeout=10),
        UPTIME_KUMA_URL,
    )

# Exit non-zero when the round-trip itself failed, OR when BOTH push endpoints
# failed after all retries (only possible on the success path — on failure we
# only attempt Pushgateway, and the round-trip failure already dominates exit).
both_pushes_failed = success and (not pushgateway_ok) and (not uptime_kuma_ok)
sys.exit(0 if (success and not both_pushes_failed) else 1)
'
              EOT
              ]
              env_from {
                secret_ref {
                  name = "mailserver-probe-secrets"
                }
              }
              resources {
                requests = {
                  memory = "64Mi"
                  cpu    = "10m"
                }
                limits = {
                  memory = "128Mi"
                }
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

# =============================================================================
# Mailserver Backup — Daily rsync of maildirs, mail-state, and log
# Pattern mirrors vaultwarden-backup (pod_affinity for RWO co-location, /backup
# write to NFS, Pushgateway metrics). Runs at 03:00 to avoid overlap with
# mysql-backup (00:30), vaultwarden-backup (*/6h), email-roundtrip (*/20m).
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
              image = "docker.io/library/alpine"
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
                #   /var/log/mail   -> log  (mail logs)
                # Each source gets its own folder, named after its subPath. Until
                # 2026-12-12 the name was basename "$src", so /var/mail and
                # /var/log/mail both went to "mail" and the log copy, with
                # --delete, wiped the maildir copy every night.
                for pair in data:/var/mail state:/var/mail-state log:/var/log/mail; do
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
                name       = "data"
                mount_path = "/var/log/mail"
                sub_path   = "log"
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

# =============================================================================
# Roundcube Backup — Daily rsync of html + enigma PVCs to NFS
# Roundcube uses two encrypted RWO PVCs (see roundcubemail.tf):
#   - roundcubemail-html-encrypted   → /var/www/html (plugins, user sessions, skin overrides)
#   - roundcubemail-enigma-encrypted → /var/roundcube/enigma (user-uploaded PGP keys)
# Losing either one = users lose plugin state + have to re-import PGP keys.
# Mirrors the mailserver-backup pattern but:
#   - pod_affinity targets app=roundcubemail (both PVCs attach to the
#     Roundcube pod, not mailserver)
#   - schedule offset by +10m (03:10) so two NFS-writers don't overlap
#   - writes to /srv/nfs/roundcube-backup/<YYYY-WW>/{html,enigma}/
# =============================================================================
module "nfs_roundcube_backup_host" {
  source             = "../../../../modules/kubernetes/nfs_volume"
  name               = "roundcube-backup-host"
  namespace          = kubernetes_namespace.mailserver.metadata[0].name
  nfs_server         = var.nfs_server
  nfs_path           = "/srv/nfs/roundcube-backup"
  storage_class_name = "nfs-pve"
}

resource "kubernetes_cron_job_v1" "roundcube-backup" {
  metadata {
    name      = "roundcube-backup"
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
    # +10 min offset vs mailserver-backup (03:00) to avoid NFS contention.
    schedule = "10 3 * * *"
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
            # RWO co-location: Roundcube PVCs are ReadWriteOnce; the backup
            # pod must land on the same node as the Roundcube pod (single
            # replica, Recreate strategy — see roundcubemail.tf).
            affinity {
              pod_affinity {
                required_during_scheduling_ignored_during_execution {
                  label_selector {
                    match_labels = {
                      app = "roundcubemail"
                    }
                  }
                  topology_key = "kubernetes.io/hostname"
                }
              }
            }
            container {
              name  = "roundcube-backup"
              image = "docker.io/library/alpine"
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

                # Roundcube data layout (from deployment volume mounts in roundcubemail.tf):
                #   /src/html   -> roundcubemail-html-encrypted   (html PVC)
                #   /src/enigma -> roundcubemail-enigma-encrypted (enigma PVC, PGP keys)
                for src in /src/html /src/enigma; do
                  [ -d "$src" ] || { echo "SKIP missing $src"; continue; }
                  name=$(basename "$src")
                  rsync -aH --delete $link_dest_arg "$src/" "$dst/$name/"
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
                " "http://prometheus-prometheus-pushgateway.monitoring:9091/metrics/job/roundcube-backup" || true
              EOT
              ]
              volume_mount {
                name       = "html"
                mount_path = "/src/html"
                read_only  = true
              }
              volume_mount {
                name       = "enigma"
                mount_path = "/src/enigma"
                read_only  = true
              }
              volume_mount {
                name       = "backup"
                mount_path = "/backup"
              }
            }
            volume {
              name = "html"
              persistent_volume_claim {
                claim_name = kubernetes_persistent_volume_claim.roundcube_html_encrypted.metadata[0].name
                read_only  = true
              }
            }
            volume {
              name = "enigma"
              persistent_volume_claim {
                claim_name = kubernetes_persistent_volume_claim.roundcube_enigma_encrypted.metadata[0].name
                read_only  = true
              }
            }
            volume {
              name = "backup"
              persistent_volume_claim {
                claim_name = module.nfs_roundcube_backup_host.claim_name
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


# =============================================================================
# Spam mailbox targeted retention (code-oy4)
#
# The @viktorbarzin.me catch-all routes to spam@viktorbarzin.me. Unbounded
# growth (~43 MiB baseline on 2026-04-18, 519 messages, top sender
# tldrnewsletter.com = 138 msgs / 8.2 MiB) makes it painful to triage.
# Profile (2026-04-18):
#   - 502/519 messages older than 14 days (97 %)
#   - 342/519 carry List-Unsubscribe:     (66 %)
#   -  21/519 carry Precedence: bulk      ( 4 %)
#   - 177/519 carry neither marker (= human-ish, 34 %)
#
# Strategy (user-signed-off 2026-04-18, do NOT blind-age-expunge):
#   - Messages older than 14 days carrying List-Unsubscribe OR
#     Precedence: bulk|list|junk OR Auto-Submitted: auto-* -> DELETE
#   - Messages older than 90 days with no automated-sender marker
#     -> DELETE (long-tail human forwards)
#   - Everything else -> KEEP
#
# Implementation: kubectl exec into the mailserver pod because the
# Maildir lives on a RWO encrypted PVC; a sibling CronJob would fail to
# attach the volume while the mailserver pod holds it. Pattern mirrors
# the `nextcloud-watchdog` in stacks/nextcloud/main.tf.
# =============================================================================
resource "kubernetes_service_account" "spam_retention" {
  metadata {
    name      = "spam-retention"
    namespace = kubernetes_namespace.mailserver.metadata[0].name
  }
}

resource "kubernetes_role" "spam_retention" {
  metadata {
    name      = "spam-retention"
    namespace = kubernetes_namespace.mailserver.metadata[0].name
  }
  rule {
    api_groups = [""]
    resources  = ["pods"]
    verbs      = ["list", "get"]
  }
  rule {
    api_groups = [""]
    resources  = ["pods/exec"]
    verbs      = ["create"]
  }
}

resource "kubernetes_role_binding" "spam_retention" {
  metadata {
    name      = "spam-retention"
    namespace = kubernetes_namespace.mailserver.metadata[0].name
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role.spam_retention.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.spam_retention.metadata[0].name
    namespace = kubernetes_namespace.mailserver.metadata[0].name
  }
}

resource "kubernetes_cron_job_v1" "spam_retention" {
  metadata {
    name      = "spam-retention"
    namespace = kubernetes_namespace.mailserver.metadata[0].name
  }
  spec {
    schedule                      = "17 */4 * * *"
    concurrency_policy            = "Forbid"
    successful_jobs_history_limit = 2
    failed_jobs_history_limit     = 3
    starting_deadline_seconds     = 300
    job_template {
      metadata {}
      spec {
        active_deadline_seconds    = 600
        backoff_limit              = 1
        ttl_seconds_after_finished = 600
        template {
          metadata {}
          spec {
            service_account_name = kubernetes_service_account.spam_retention.metadata[0].name
            restart_policy       = "Never"
            container {
              name  = "spam-retention"
              image = "bitnami/kubectl:latest"
              command = ["/bin/bash", "-c", <<-EOF
                set -euo pipefail

                POD=$(kubectl -n mailserver get pods -l app=mailserver -o jsonpath='{.items[0].metadata.name}')
                if [ -z "$POD" ]; then
                  echo "ERROR: no mailserver pod found" >&2
                  exit 1
                fi
                echo "Targeting pod $POD"

                # Stream the retention script to python3 inside the mailserver
                # container via stdin. Keeping the logic in Python avoids the
                # POSIX-sh/awk fragility around stat(1) differences and header
                # matching.
                kubectl -n mailserver exec -i "$POD" -c docker-mailserver -- python3 - <<'PYEOF'
                import os
                import re
                import sys
                import time

                SPAM = "/var/mail/viktorbarzin.me/spam/cur"
                # Retention thresholds, in days, one per rule.
                AUTOMATED_MAX_AGE_DAYS = 14
                HUMAN_MAX_AGE_DAYS     = 90
                HEADER_SCAN_BYTES      = 65536

                AUTO_PATTERNS = (
                    re.compile(rb"^list-unsubscribe:", re.IGNORECASE),
                    re.compile(rb"^precedence:\s*(bulk|list|junk)", re.IGNORECASE),
                    re.compile(rb"^auto-submitted:\s*auto-", re.IGNORECASE),
                )

                def is_automated(path):
                    try:
                        with open(path, "rb") as fh:
                            head = fh.read(HEADER_SCAN_BYTES)
                    except OSError:
                        return False
                    hdr, _, _ = head.partition(b"\r\n\r\n")
                    if hdr == head:
                        hdr, _, _ = head.partition(b"\n\n")
                    for line in hdr.splitlines():
                        for pat in AUTO_PATTERNS:
                            if pat.search(line):
                                return True
                    return False

                if not os.path.isdir(SPAM):
                    print(f"SKIP: {SPAM} does not exist")
                    sys.exit(0)

                now = time.time()
                scanned = auto_deleted = human_deleted = kept = errors = 0

                for entry in sorted(os.listdir(SPAM)):
                    path = os.path.join(SPAM, entry)
                    try:
                        st = os.stat(path)
                    except OSError:
                        errors += 1
                        continue
                    if not os.path.isfile(path):
                        continue
                    scanned += 1
                    age_days = (now - st.st_mtime) / 86400
                    automated = is_automated(path)

                    if automated and age_days > AUTOMATED_MAX_AGE_DAYS:
                        try:
                            os.unlink(path)
                            auto_deleted += 1
                        except OSError:
                            errors += 1
                        continue
                    if (not automated) and age_days > HUMAN_MAX_AGE_DAYS:
                        try:
                            os.unlink(path)
                            human_deleted += 1
                        except OSError:
                            errors += 1
                        continue
                    kept += 1

                # Metric lines (Pushgateway-compatible format). The parent
                # kubectl wrapper logs them for now; Pushgateway integration
                # is a follow-up.
                print(f"spam_retention_scanned_total {scanned}")
                print(f"spam_retention_auto_deleted_total {auto_deleted}")
                print(f"spam_retention_human_deleted_total {human_deleted}")
                print(f"spam_retention_kept_total {kept}")
                print(f"spam_retention_errors_total {errors}")

                sys.exit(1 if errors else 0)
                PYEOF

                # Refresh Dovecot index so IMAP sees the deletions immediately.
                kubectl -n mailserver exec "$POD" -c docker-mailserver -- \
                  doveadm force-resync -u spam@viktorbarzin.me INBOX/spam || true

                echo "Retention pass complete"
              EOF
              ]
              resources {
                requests = {
                  cpu    = "10m"
                  memory = "32Mi"
                }
                limits = {
                  memory = "128Mi"
                }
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
