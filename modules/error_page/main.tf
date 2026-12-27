# The one Error page template (spec specs/009-error-pages, look.one-template).
# Every Error page, the Outage page, mx2's /error.html and the Saved page notice
# come from these files:
#   error_page.html  the page; tokens {{title}} {{headline}} {{body}}
#                    {{site_description}} {{dot}} {{status_code}}
#                    {{rendered_at}} {{status_list}}
#   saved_bar.html   the closable notice card on a Saved page; tokens {{site}} {{saved_at}}
#   causes.json      the words per cause (words.per-cause); headline and body
#                    may hold {{site}} and {{host}}
#
# Render rule, the same in every renderer (the outage Worker in
# stacks/cloudflared, the error-page Traefik plugin in stacks/traefik, and
# outage_page_shared below):
#   1. site is the host's name, or "viktorbarzin.me" when it has none; a host
#      with no name also shows no description (site.fallback).
#   2. In the cause's headline and body, replace {{site}} and {{host}} with the
#      raw values in one pass, then HTML-escape the result (& < > " ').
#   3. Replace every template token with its escaped value in one pass, so a
#      name that holds a token is shown as typed. {{status_list}} is "1" or "".
# Tests: error_page.test.js here (bun test) and the renderers' own tests.

locals {
  template    = file("${path.module}/error_page.html")
  saved_bar   = file("${path.module}/saved_bar.html")
  causes_json = file("${path.module}/causes.json")
  causes      = jsondecode(local.causes_json)

  # causes.json is the file meant for routine word edits, and the error-page
  # Traefik plugin refuses to start on a bad one (parseCauses in
  # stacks/traefik/modules/traefik/error-page-plugin/render.go). The plugin
  # sits on the websecure entrypoint, so a refused config would take down
  # every HTTPS router. These checks mirror parseCauses, plus the outage cause
  # the Worker and mx2 need, and fail the plan before the cluster sees the
  # edit. A value's JSON type is read through jsonencode(): a number encodes
  # as digits, a string with a leading quote, a bool as true or false.
  required_causes = ["outage", "500", "502", "503", "504", "403", "404"]
  # Iterate local.causes itself: a conditional or list conversion would unify
  # the entries' types and turn numbers and bools into strings.
  cause_keys = [for c in local.causes : try(tostring(c.key), "")]
  causes_problems = concat(
    startswith(trimspace(local.causes_json), "[") ? [] : ["causes.json must be a JSON array"],
    [for k in local.required_causes : "cause \"${k}\" is missing" if !contains(local.cause_keys, k)],
    [for k in distinct(local.cause_keys) : "cause \"${k}\" appears more than once" if length([for x in local.cause_keys : x if x == k]) > 1],
    flatten([for i, c in local.causes : [
      for problem in [
        can(regex("^\"", jsonencode(c.key))) && try(c.key, "") != "" ? "" : "needs a non-empty string key",
        can(regex("^[0-9]+$", jsonencode(c.status))) ? "" : "has status ${try(jsonencode(c.status), "missing")}, want a whole number",
        can(regex("^\"", jsonencode(c.headline))) && trimspace(try(c.headline, "")) != "" ? "" : "has an empty or missing headline",
        can(regex("^\"", jsonencode(c.body))) ? "" : "needs a string body",
        contains(["\"red\"", "\"amber\"", "\"grey\""], try(jsonencode(c.dot), "")) ? "" : "has dot ${try(jsonencode(c.dot), "missing")}, want red, amber or grey",
        contains(["true", "false"], try(jsonencode(c.status_list), "")) ? "" : "needs status_list true or false",
        can(tonumber(c.key)) && can(regex("^[0-9]+$", jsonencode(c.status))) && try(tonumber(c.key) != c.status, false) ? "has status ${c.status}, which differs from its key" : "",
        try(c.key, "") == "outage" && try(c.status, 0) != 503 ? "must have status 503" : "",
      ] : "cause \"${try(tostring(c.key), i)}\" ${problem}" if problem != ""
    ]]),
  )

  # mx2 serves a static file, so its copy is rendered here: the outage cause,
  # the shared name, no description, and an empty rendered_at so the page
  # shows the time the visitor opened it (mx2.same-page). Its words hold no
  # {{host}}, and the values hold no token, so plain replace() calls match the
  # one-pass rule.
  shared_name  = "viktorbarzin.me"
  outage_cause = one([for c in local.causes : c if try(c.key, "") == "outage"])
  outage_text = {
    for field in ["headline", "body"] : field => replace(replace(replace(replace(replace(
      replace(local.outage_cause[field], "{{site}}", local.shared_name),
    "&", "&amp;"), "<", "&lt;"), ">", "&gt;"), "\"", "&quot;"), "'", "&#39;")
  }
  outage_tokens = {
    "{{title}}"            = local.outage_text.headline
    "{{headline}}"         = local.outage_text.headline
    "{{body}}"             = local.outage_text.body
    "{{site_description}}" = ""
    "{{dot}}"              = local.outage_cause.dot
    "{{status_code}}"      = tostring(local.outage_cause.status)
    "{{rendered_at}}"      = ""
    "{{status_list}}"      = local.outage_cause.status_list ? "1" : ""
  }
  outage_page_shared = replace(replace(replace(replace(replace(replace(replace(replace(local.template,
    "{{title}}", local.outage_tokens["{{title}}"]),
    "{{headline}}", local.outage_tokens["{{headline}}"]),
    "{{body}}", local.outage_tokens["{{body}}"]),
    "{{site_description}}", local.outage_tokens["{{site_description}}"]),
    "{{dot}}", local.outage_tokens["{{dot}}"]),
    "{{status_code}}", local.outage_tokens["{{status_code}}"]),
    "{{rendered_at}}", local.outage_tokens["{{rendered_at}}"]),
  "{{status_list}}", local.outage_tokens["{{status_list}}"])
}

output "template" {
  description = "error_page.html, the Error page template."
  value       = local.template
}

output "saved_bar" {
  description = "saved_bar.html, the closable notice card the outage Worker adds to a Saved page."
  value       = local.saved_bar
}

output "causes" {
  description = "causes.json decoded: a list of {key, status, headline, body, dot, status_list}."
  value       = local.causes

  precondition {
    condition     = length(local.causes_problems) == 0
    error_message = "modules/error_page/causes.json: ${join("; ", local.causes_problems)}."
  }
}

output "causes_json" {
  description = "causes.json as written, for renderers that take JSON."
  value       = local.causes_json

  precondition {
    condition     = length(local.causes_problems) == 0
    error_message = "modules/error_page/causes.json: ${join("; ", local.causes_problems)}."
  }
}

output "outage_page_shared" {
  description = "The Outage page with the shared name, fully rendered, for mx2's static /error.html."
  value       = local.outage_page_shared

  precondition {
    condition     = length(local.causes_problems) == 0
    error_message = "modules/error_page/causes.json: ${join("; ", local.causes_problems)}."
  }
}
