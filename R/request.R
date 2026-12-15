# Request defaults.
#
# Everything a request needs before it goes out, in one place, so a client
# author gets the policy for free rather than remembering it.

#' Build a User-Agent that identifies your caller
#'
#' Public sources ask callers to identify themselves. A caller identity plus a
#' contact route let a source operator reach you before they rate-limit you.
#'
#' A consumer passes its own name, or sets `BIOHTTP_CALLER_IDENTITY`,
#' `BIOHTTP_CALLER_VERSION`, `BIOHTTP_CONTACT_URL`, and `BIOHTTP_CONTACT_EMAIL`
#' so a hosted deployment can set them without touching code.
#'
#' The string names the caller first and biohttp second, as two product
#' tokens: `my-shiny-app/1.2.0 biohttp/0.2.0 (+url; mailto:email)`. The caller's
#' token carries a version only when one is known, so a log never shows an app
#' version that does not exist. With no caller identity, only the biohttp
#' token is sent.
#'
#' @param identity The calling application's name. Defaults to
#'   `BIOHTTP_CALLER_IDENTITY`. `"biohttp"`, the fallback, sends the biohttp
#'   token alone.
#' @param version The calling application's version. Defaults to
#'   `BIOHTTP_CALLER_VERSION`. Left off the caller's token when blank.
#' @param url A URL an operator can look up, usually the app's repository.
#'   Defaults to `BIOHTTP_CONTACT_URL`.
#' @param email A contact address. Defaults to `BIOHTTP_CONTACT_EMAIL`. Left out
#'   of the string entirely when blank, rather than printed empty.
#'
#' @return A single string.
#'
#' @examples
#' user_agent("my-shiny-app", "1.2.0", email = "ops@example.org")
#' user_agent("my-client-package", "0.4.0")
#'
#' @export
user_agent <- function(
  identity = env_chr("BIOHTTP_CALLER_IDENTITY", "biohttp"),
  version = env_chr("BIOHTTP_CALLER_VERSION", ""),
  url = env_chr("BIOHTTP_CONTACT_URL", ""),
  email = env_chr("BIOHTTP_CONTACT_EMAIL", "")
) {
  # biohttp's own version used to fill in for a caller that gave none, so
  # user_agent("my-shiny-app") sent the version of biohttp as the app's (#62).
  own <- paste0("biohttp/", getNamespaceVersion("biohttp"))
  caller <- if (is_blank(identity) || identical(identity, "biohttp")) {
    NULL
  } else if (is_blank(version)) {
    identity
  } else {
    paste0(identity, "/", version)
  }
  products <- paste(c(caller, own), collapse = " ")
  parts <- c(
    if (!is_blank(url)) paste0("+", url),
    if (!is_blank(email)) paste0("mailto:", email)
  )
  if (length(parts) == 0) {
    return(products)
  }
  sprintf("%s (%s)", products, paste(parts, collapse = "; "))
}

# is_transient(), less a response that asks for a wait past the ceiling. httr2
# sleeps the full Retry-After before its next try, so retrying that response
# would hold the call for as long as the source asked (#58).
retry_is_transient <- function(resp) {
  is_transient(resp) && !pause_too_long(httr2::resp_retry_after(resp))
}

# Indirection so req_defaults() can default its `user_agent` argument without
# the argument name shadowing the function of the same name.
default_user_agent <- function() {
  user_agent()
}

#' Is a response worth retrying
#'
#' A 429 and the standard 5xx codes are transient. Everything else is a settled
#' answer, and retrying it just spends someone else's capacity.
#'
#' @param resp An httr2 response.
#'
#' @return A single logical.
#'
#' @examples
#' is_transient(httr2::response(status_code = 503))
#' is_transient(httr2::response(status_code = 404))
#'
#' @export
is_transient <- function(resp) {
  httr2::resp_status(resp) %in% c(429L, 500L, 502L, 503L, 504L)
}

#' Apply the shared request options
#'
#' Timeout, bounded retry on transient failures, an attributable user agent, and
#' optionally a throttle and headers.
#'
#' httr2 retries a 429 and the standard 5xx codes (see [is_transient()]).
#' [perform()] and the batched path in [perform_many()] also retry a request
#' that got no response, such as a timeout or a dropped connection, within the
#' same `max_tries`. A failure that would only repeat is not retried: a host
#' name that does not resolve, a certificate that does not verify, or a reply
#' curl refuses to read. The wait before such a retry starts at
#' `BIOHTTP_RETRY_BASE_PAUSE` seconds, 2 by default, and doubles each time.
#'
#' A response whose `Retry-After` asks for more than
#' `BIOHTTP_RATELIMIT_MAX_PAUSE` seconds (60 by default) is not retried, since
#' httr2 would sleep that whole wait first. It comes back at once, and the
#' envelope carries the requested wait in `retry_after`.
#'
#' `req_error()` is disarmed here on purpose. httr2 would otherwise raise on a
#' non-2xx, and this package normalizes every outcome into an envelope instead,
#' so [perform()] needs the response object rather than a condition.
#'
#' Headers are attached with `.redact` set to their names, so a token never
#' prints in an inspected request, a log line, or an error message. Header auth
#' also keeps the secret out of the URL, where it would end up in access logs.
#'
#' @param req An httr2 request.
#' @param timeout Seconds before the request is abandoned.
#' @param max_tries Total attempts, including the first.
#' @param headers A named list of headers. All of them are marked sensitive.
#' @param throttle An optional list with `capacity`, `fill_time_s`, and `realm`.
#'   httr2 token buckets are per process, so a realm keyed on the host gives one
#'   honest bucket per host. Defaults to the request's own host.
#' @param user_agent The User-Agent string. See [user_agent()].
#' @param curl_options An optional named list of curl options, passed to
#'   [httr2::req_options()]. They change how a request travels, not what it
#'   asks for, so they are not part of the cache key. A host whose replies
#'   HTTP/2 refuses can be asked for HTTP/1.1 with
#'   `list(http_version = 2L)`.
#'
#' @return The request, with the options applied.
#'
#' @examples
#' req_defaults(httr2::request("https://example.org"), timeout = 5)
#'
#' # A key-gated source. The token is redacted from anything printable.
#' req_defaults(
#'   httr2::request("https://example.org"),
#'   headers = list(Authorization = "Bearer secret-token")
#' )
#'
#' @export
req_defaults <- function(
  req,
  timeout = 20,
  max_tries = 3,
  headers = NULL,
  throttle = NULL,
  user_agent = default_user_agent(),
  curl_options = NULL
) {
  req <- httr2::req_timeout(req, timeout)
  # httr2 retries transient responses. A failure with no response is retried
  # by perform() and the batched path, which can tell a timeout from a failure
  # that would only repeat. httr2's retry_on_failure retries both (#59).
  req <- httr2::req_retry(
    req,
    max_tries = max_tries,
    is_transient = retry_is_transient
  )
  # Do not let httr2 raise on an HTTP error; perform() normalizes it instead.
  req <- httr2::req_error(req, is_error = function(resp) FALSE)
  req <- httr2::req_user_agent(req, user_agent)
  if (!is.null(throttle)) {
    req <- httr2::req_throttle(
      req,
      capacity = throttle$capacity %||% 10,
      fill_time_s = throttle$fill_time_s %||% 1,
      realm = throttle$realm %||% url_host(req$url)
    )
  }
  if (length(curl_options) > 0) {
    req <- do.call(httr2::req_options, c(list(req), curl_options))
  }
  if (!is.null(headers) && length(headers) > 0) {
    req <- do.call(
      httr2::req_headers,
      c(list(req), headers, list(.redact = names(headers)))
    )
  }
  req
}
