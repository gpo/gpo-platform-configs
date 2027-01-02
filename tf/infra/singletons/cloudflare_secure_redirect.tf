# Send visitors of secure.gpo.ca's public pages to gpo.ca while CiviCRM is
# frozen. The rules themselves sit in cloudflare_ruleset.www_gpo_ca_redirect
# (cloudflare_domains.tf): Cloudflare allows one ruleset per zone per phase.
# See docs/cloudflare-waf.md.
#
# https://github.com/gpo/gpo-platform-configs/issues/274

locals {
  # "off": the rules exist but are disabled.
  # "test": they apply only to a browser carrying the test cookie below.
  # "on": they apply to every visitor without the staff cookie.
  secure_redirect_mode = "off"

  secure_redirect_donate_url  = "https://gpo.ca/donate/"
  secure_redirect_join_url    = "https://gpo.ca/join/"
  secure_redirect_riding_url  = "https://gpo.ca/donate-locally/"
  secure_redirect_contact_url = "https://gpo.ca/contact/"
  # Most links to the secure site are petitions, so the rest land here.
  secure_redirect_default_url = "https://gpo.ca/take-action/"

  secure_redirect_test_cookie = "gpo_secure_redirect_test=1"

  # Paths that keep working while the redirect is on. Matched on the
  # lowercased path, by prefix.
  secure_redirect_open_prefixes = [
    # Unsubscribe and opt-out links in emails already sent.
    "/civicrm/mailing/unsubscribe",
    "/civicrm/mailing/optout",
    # Airmail's public "remove my email address" page.
    "/civicrm/deletemyemail",
    # Click and open tracking, and "view in browser", for emails already sent.
    "/civicrm/mailing/url",
    "/civicrm/mailing/open",
    "/civicrm/mailing/view",
    # Open tracking in tax-receipt emails.
    "/civicrm/cdntaxreceipts/open",
    # SendGrid's event webhook (bounces, spam reports, unsubscribes).
    "/civicrm/airmail/webhook",
    # Payment processors' callbacks.
    "/civicrm/payment/ipn",
    # Files uploaded to CiviCRM and linked from emails.
    "/civicrm/file",
    # Scripts and styles CiviCRM builds for the open pages.
    "/civicrm/asset/",
    # Help Scout's contact sidebar, which only reads.
    "/integrations/helpscout_app",
  ]

  # Static files stay open, but no path under them that names ".php"
  # anywhere, or encodes a "p" or "h" in either case (%70, %68, %50, %48)
  # the origin could decode into one: the old extern/url.php and open.php click-tracking scripts under
  # /sites/ already fail, and Drupal's /core/*.php scripts are for staff.
  # Other encodings, such as %20 in a file name, stay open.
  secure_redirect_static_prefixes = [
    # Drupal's public files: images in sent emails, and the styles the open
    # pages above load.
    "/files/",
    "/sites/",
    # Scripts and styles the open pages load.
    "/core/",
    "/libraries/",
    "/themes/",
  ]

  secure_redirect_open_expression = format(
    "(%s or ((%s) and not (lower(http.request.uri.path) contains \".php\") and not (lower(http.request.uri.path) contains \"%%70\") and not (lower(http.request.uri.path) contains \"%%68\") and not (lower(http.request.uri.path) contains \"%%50\") and not (lower(http.request.uri.path) contains \"%%48\")) or lower(http.request.uri.path) eq \"/favicon.ico\")",
    join(" or ", [for p in local.secure_redirect_open_prefixes : format("starts_with(lower(http.request.uri.path), %q)", p)]),
    join(" or ", [for p in local.secure_redirect_static_prefixes : format("starts_with(lower(http.request.uri.path), %q)", p)]),
  )

  # An open prefix only counts on a path with no dot segments or encoded
  # slashes, so "/files/../civicrm/contribute/transact" is still redirected.
  secure_redirect_safe_path_expression = "(not (lower(http.request.uri.path) contains \"..\") and not (lower(http.request.uri.path) contains \"%2e\") and not (lower(http.request.uri.path) contains \"%2f\"))"

  # Staff carry a cookie only they know, set once per browser. Drupal's own
  # session cookie can't stand in for it: the public contribution pages give
  # signed-out visitors one too.
  secure_redirect_staff_expression = format("(http.cookie contains %q)", "gpo_staff=${random_password.secure_redirect_staff_cookie.result}")

  # Plain http requests are left to the site's own redirect to https, where a
  # staff browser sends its cookie: the cookie is set as secure.
  secure_redirect_gate = join(" and ", compact([
    "(http.host eq \"secure.gpo.ca\")",
    "ssl",
    "not ${local.secure_redirect_staff_expression}",
    "not (${local.secure_redirect_open_expression} and ${local.secure_redirect_safe_path_expression})",
    local.secure_redirect_mode == "test" ? format("(http.cookie contains %q)", local.secure_redirect_test_cookie) : "",
  ]))

  # Recurring-gift self-service: changes there would land in the frozen
  # CiviCRM only, so donors are sent to the contact page to make them.
  secure_redirect_recurring_prefixes = [
    "/civicrm/contribute/unsubscribe",
    "/civicrm/contribute/updatebilling",
    "/civicrm/contribute/updaterecur",
    "/iframe.php/civicrm/contribute/unsubscribe",
    "/iframe.php/civicrm/contribute/updatebilling",
    "/iframe.php/civicrm/contribute/updaterecur",
  ]

  secure_redirect_donate_prefixes = [
    "/civicrm/contribute/",
    "/civicrm/iatsjson",
    "/iframe.php/civicrm/contribute/",
    "/donate",
  ]

  # Giving to one riding: the page that redirects to gpo.ca's own, and the
  # riding association (148) and candidate (202) contribution pages. Their
  # links carry ?riding=, which gpo.ca's page reads.
  secure_redirect_riding_expression = join(" or ", [
    "starts_with(lower(http.request.uri.path), \"/donate-locally\")",
    "(lower(http.request.uri.path) contains \"/civicrm/contribute/transact\" and (any(http.request.uri.args[\"id\"][*] eq \"148\") or any(http.request.uri.args[\"id\"][*] eq \"202\")))",
  ])

  # The membership form.
  secure_redirect_join_expression = "(lower(http.request.uri.path) contains \"/civicrm/contribute/transact\" and any(http.request.uri.args[\"id\"][*] eq \"23\"))"

  secure_redirect_donate_expression = join(" or ", [
    for p in local.secure_redirect_donate_prefixes : format("starts_with(lower(http.request.uri.path), %q)", p)
  ])

  # Drops CiviCRM-only parameters: these requests go on without their query,
  # so a mailed link with a checksum loses its ?riding= and ?source= too.
  secure_redirect_drop_query_expression = "http.request.uri.query contains \"cs=\""

  # match "" matches every path. The first matching rule wins.
  secure_redirect_rules = [
    {
      description = "302 secure.gpo.ca recurring-gift pages -> gpo.ca contact"
      match       = join(" or ", [for p in local.secure_redirect_recurring_prefixes : format("starts_with(lower(http.request.uri.path), %q)", p)])
      target      = local.secure_redirect_contact_url
      keep_query  = false
    },
    {
      description = "302 secure.gpo.ca support-mike -> gpo.ca Guelph giving"
      match       = "starts_with(lower(http.request.uri.path), \"/support-mike\")"
      # Keeping the visitor's query would replace the riding.
      target     = "${local.secure_redirect_riding_url}?riding=33"
      keep_query = false
    },
    {
      description = "302 secure.gpo.ca riding giving, CiviCRM-only parameters -> gpo.ca donate-locally"
      match       = "(${local.secure_redirect_riding_expression}) and ${local.secure_redirect_drop_query_expression}"
      target      = local.secure_redirect_riding_url
      keep_query  = false
    },
    {
      description = "302 secure.gpo.ca riding giving -> gpo.ca donate-locally"
      match       = local.secure_redirect_riding_expression
      target      = local.secure_redirect_riding_url
      # Carries ?riding= and ?source= through.
      keep_query = true
    },
    {
      description = "302 secure.gpo.ca membership form, CiviCRM-only parameters -> gpo.ca join"
      match       = "${local.secure_redirect_join_expression} and ${local.secure_redirect_drop_query_expression}"
      target      = local.secure_redirect_join_url
      keep_query  = false
    },
    {
      description = "302 secure.gpo.ca membership form -> gpo.ca join"
      match       = local.secure_redirect_join_expression
      target      = local.secure_redirect_join_url
      # Carries ?source= codes through.
      keep_query = true
    },
    {
      description = "302 secure.gpo.ca contribution pages, CiviCRM-only parameters -> gpo.ca donate"
      match       = "(${local.secure_redirect_donate_expression}) and ${local.secure_redirect_drop_query_expression}"
      target      = local.secure_redirect_donate_url
      keep_query  = false
    },
    {
      description = "302 secure.gpo.ca contribution pages -> gpo.ca donate"
      match       = local.secure_redirect_donate_expression
      target      = local.secure_redirect_donate_url
      # Carries ?source= codes through to the donate page.
      keep_query = true
    },
    {
      description = "302 secure.gpo.ca public pages -> gpo.ca"
      match       = ""
      target      = local.secure_redirect_default_url
      keep_query  = false
    },
  ]
}

resource "random_password" "secure_redirect_staff_cookie" {
  length  = 40
  special = false
}

output "secure_redirect_staff_cookie" {
  value       = "gpo_staff=${random_password.secure_redirect_staff_cookie.result}"
  sensitive   = true
  description = "Cookie that lets staff past the secure.gpo.ca redirect. Set it on https://secure.gpo.ca/favicon.ico only; see docs/cloudflare-waf.md."
}
