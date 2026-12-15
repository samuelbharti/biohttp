# Perform, and the convenience wrappers over it.
#
# perform() is where the three failure classes are told apart, and getting that
# separation right is most of the reason this package exists:
#
#   1. Transport failure. No HTTP response at all. The host may be down, so this
#      counts against the breaker.
#   2. A non-2xx response. The host answered, so it is reachable. The status
#      maps onto the enum and the breaker is cleared.
#   3. A 2xx whose body will not parse. The host answered, so it is reachable.
#      This is a data error for this call, not a reason to stop dispatching to
#      the host.
#
# Only the first of the three touches the breaker as a failure. Three of the
# four app-local layers this replaces got that wrong in one direction or
# another, by wrapping the body parse in the same tryCatch as the request and
# then reading a missing status code as "the host is down".

#' Perform a request and normalize the result
#'
#' Never raises on an HTTP or a parse failure. Returns an envelope for every
#' outcome, so a caller branches on `res$status` and writes no `tryCatch()` of
#' its own.
#'
#' For a 4xx or a 5xx, `detail` carries up to 300 characters of what the
#' service said: its `message`, `error` or `detail` field when the body is
#' JSON, otherwise the text with any HTML tags removed. Credentials passed in
#' `secret_query` or in a redacted header are removed from it.
#'
#' Short-circuits to a `skipped` envelope without sending anything when the
#' host's breaker is open. See [breaker_open()].
#'
#' @section Rate limits:
#' Before sending, the call waits out any pause recorded for the host (see
#' [ratelimit_wait()]). A pause longer than `BIOHTTP_RATELIMIT_MAX_PAUSE` (60
#' seconds by default) is not waited out: the call returns `rate_limited` at
#' once, with the remaining wait in `retry_after`. Once such a pause has held
#' for that long, the next call goes out to see whether the host is back. A
#' 429 or a 503 records a pause for the next call to the same host, from
#' `Retry-After` when the response sent one.
#'
#' The request must have been through [req_defaults()], which disarms httr2's
#' error raising. Without that, `req_perform()` throws on a non-2xx and a
#' perfectly reachable host is recorded as a transport failure.
#'
#' @param req An httr2 request, prepared with [req_defaults()].
#' @param source A friendly label for the service, used in the user-facing
#'   message. For example `"gnomAD"`.
#' @param secret_query A named list of query-string credentials. Appended here
#'   rather than by the caller, so `req` itself never carries them and neither
#'   does anything built from `req$url`. See [redact_secrets()].
#'
#' @return An envelope. See [envelope()].
#'
#' @examples
#' breaker_reset()
#' req <- req_defaults(httr2::request("https://mock.test/x"))
#'
#' httr2::with_mocked_responses(
#'   list(httr2::response(
#'     status_code = 200,
#'     headers = list(`content-type` = "application/json"),
#'     body = charToRaw('{"symbol":"BRCA1"}')
#'   )),
#'   perform(req, "MyGene")$data$symbol
#' )
#'
#' @export
perform <- function(req, source = "API", secret_query = NULL) {
  perform_with(req, source, read_json_body, secret_query)
}

# The two body readers, named rather than inline so the parallel path in
# parallel.R can ask for the same one by name and the JSON options cannot drift
# between the serial and the batched entry points.
read_json_body <- function(resp) {
  httr2::resp_body_json(resp, check_type = FALSE, simplifyVector = FALSE)
}

read_text_body <- function(resp) {
  httr2::resp_body_string(resp)
}

# The shared core. perform() and perform_text() differ only in how they read a
# 2xx body, so everything that matters (the breaker rule, the three failure
# classes, the envelope construction) lives here once. Keeping the two entry
# points as thin wrappers is the whole point of this package: two near-identical
# copies is how the four app-local layers drifted apart in the first place.
perform_with <- function(
  req,
  source,
  read_body,
  secret_query = NULL,
  sleep = Sys.sleep
) {
  host <- url_host(req$url)
  if (breaker_open(host)) {
    return(status_skipped(
      source = source,
      detail = paste0(host, " breaker open")
    ))
  }
  # The same pause a batch honors. Without it a single call went straight
  # back to a host at the rate that had just hit its limit. A pause past the
  # ceiling is not waited out; once it has held for the ceiling, this call
  # goes out as a probe (see ratelimit_probe_due()).
  remaining <- ratelimit_remaining(host)
  probing <- pause_too_long(remaining)
  if (probing && !ratelimit_probe_due(host)) {
    return(status_paused(source, host, remaining))
  }
  if (!probing) {
    ratelimit_wait(host, sleep = sleep)
  }
  # The secret goes on here, at dispatch, and nowhere earlier. Everything built
  # from the request before this point (the cache key, anything printable) sees
  # a URL with no credential in it. See R/secrets.R.
  secrets <- request_secrets(req, secret_query)
  req <- apply_secret_query(req, secret_query)
  # Only a transport failure trips the breaker, so the request itself is the
  # sole thing wrapped here. Once a response is in hand the host is reachable,
  # even for a 5xx or an unparsable body, and body parsing must not be mistaken
  # for the host being down. req_error() is disarmed in req_defaults(), so
  # req_perform() only throws on a genuine transport failure.
  #
  # httr2 retries a transient response itself. A failure with no response is
  # retried here, so a timeout or a dropped connection gets another try and a
  # failure that would only repeat, such as an unknown host, does not (#59).
  # Each try spends from the same max_tries.
  tries <- retry_max_tries(req)
  sent <- 0L
  repeat {
    attempt <- perform_once(req)
    sent <- sent + attempt$sent
    resp <- attempt$resp
    retry <- inherits(resp, "condition") &&
      is_retryable_failure(resp) &&
      sent < tries
    if (!retry) {
      break
    }
    sleep(failure_backoff(sent))
    req <- httr2::req_retry(
      req,
      max_tries = tries - sent,
      is_transient = retry_is_transient
    )
  }
  res <- classify_result(resp, source, host, read_body, secrets)
  transport_stats_record(
    host,
    dispatched = sent,
    retried = sent - 1L,
    rate_limited = identical(res$status, "rate_limited")
  )
  if (asked_to_slow_down(res)) {
    ratelimit_record(host, retry_after = res$retry_after)
  } else if (probing) {
    ratelimit_clear(host)
  }
  res
}

# One req_perform() call, with httr2's own retries inside it, and how many
# requests it sent. httr2 signals httr2_fetch with that number once it is done.
# Without the signal, as under a mocked response, each httr2_retry stands for
# one request after the first.
perform_once <- function(req) {
  count <- new.env(parent = emptyenv())
  count$fetched <- NA_integer_
  count$retries <- 0L
  resp <- withCallingHandlers(
    tryCatch(httr2::req_perform(req), error = function(e) e),
    httr2_retry = function(cnd) count$retries <- count$retries + 1L,
    httr2_fetch = function(cnd) count$fetched <- as.integer(cnd$n)
  )
  sent <- if (is.na(count$fetched)) count$retries + 1L else count$fetched
  list(resp = resp, sent = max(1L, sent))
}

# The max_tries req_defaults() gave the request, read from httr2's retry
# policy. A request with no policy gets one try.
retry_max_tries <- function(req) {
  tries <- suppressWarnings(as.integer(req$policies$retry_max_tries))
  if (length(tries) != 1L || is.na(tries) || tries < 1L) 1L else tries
}

# The wait before trying a failed request again: the same exponential backoff
# the batched path uses, kept under the pause ceiling.
failure_backoff <- function(attempt, base_pause = retry_base_pause()) {
  min(
    base_pause * 2^(attempt - 1) * stats::runif(1, 0.8, 1.2),
    ratelimit_max_pause()
  )
}

# Turn the outcome of a performed request into an envelope, and record what that
# outcome means for the host.
#
# Split out of perform_with() so the batched path in parallel.R classifies
# through exactly this function. The three failure classes are the reason this
# package exists, and two copies of them is how the four app-local layers drifted
# apart in the first place.
#
# `resp` is either an httr2 response or the condition raised when no response
# arrived at all. req_perform() and req_perform_parallel(on_error = "continue")
# both hand back that same pair of possibilities.
#
# `secrets` are the values to keep out of every message built here: the
# query-string credentials and the request's redacted headers. See
# request_secrets() in R/secrets.R.
classify_result <- function(
  resp,
  source,
  host,
  read_body,
  secrets = NULL
) {
  if (inherits(resp, "condition")) {
    malformed <- is_malformed_reply(resp)
    breaker_record(host, reachable = malformed)
    detail <- if (malformed) {
      paste0(
        source,
        " sent a reply curl refused: ",
        conditionMessage(resp),
        "\nTo ask for HTTP/1.1, pass curl_options = list(http_version = 2L)."
      )
    } else {
      paste0("Could not reach ", source, ": ", conditionMessage(resp))
    }
    return(envelope(
      classify_condition(resp),
      source = source,
      http = NA_integer_,
      error = http_error_message(source, condition = resp),
      # A curl failure message normally carries the URL that failed, which is
      # the one place a query-string credential can still surface.
      detail = redact_secrets(detail, secrets)
    ))
  }
  http <- httr2::resp_status(resp)
  breaker_record(host, reachable = TRUE)
  if (http < 200 || http >= 300) {
    excerpt <- error_body_excerpt(resp, secrets)
    return(envelope(
      classify_http(http),
      source = source,
      http = http,
      error = http_error_message(source, http = http),
      detail = paste0(
        source,
        " returned HTTP ",
        http,
        if (!is.null(excerpt)) paste0(": ", excerpt)
      ),
      # NA when the response carried no Retry-After. Read unconditionally
      # here, not only for 429, because a 503 can carry one too and the
      # batched retry path in parallel.R treats both as retryable.
      retry_after = httr2::resp_retry_after(resp)
    ))
  }
  if (!httr2::resp_has_body(resp)) {
    # A 204, or a 200 with nothing in it. The source answered and had nothing
    # to send, which is no_data. Reading the body would raise, and the result
    # would come back as an error (#55).
    return(status_no_data(
      source = source,
      http = http,
      detail = paste0(source, " returned HTTP ", http, " with no body")
    ))
  }
  body <- tryCatch(read_body(resp), error = function(e) e)
  if (inherits(body, "condition")) {
    # A 2xx whose body is not what we expected: an HTML error page, a proxy
    # interstitial, a truncated response. The host answered, so the breaker was
    # already cleared above and stays cleared.
    return(status_error(
      source = source,
      http = http,
      error = http_error_message(source, http = http),
      detail = redact_secrets(
        paste0(
          source,
          " returned an unreadable body: ",
          conditionMessage(body)
        ),
        secrets
      )
    ))
  }
  status_ok(data = body, source = source, http = http)
}

# A short excerpt of what a service said along with a 4xx or 5xx, or NULL.
# Many put the reason for a 400 in the body, and the reason is what a caller
# needs to fix the request (#52). `error`, the sentence a user reads, does not
# change; the excerpt goes in `detail` only.
#
# Redacted before it is cut, so a cut cannot leave half a credential behind.
# Some services echo the request URL in their error text.
ERROR_EXCERPT_CHARS <- 300L

error_body_excerpt <- function(resp, secrets = NULL) {
  if (!httr2::resp_has_body(resp)) {
    return(NULL)
  }
  text <- tryCatch(
    suppressWarnings(httr2::resp_body_string(resp)),
    error = function(e) NULL
  )
  if (is.null(text) || is.na(text) || !nzchar(trimws(text))) {
    return(NULL)
  }
  # A JSON error body usually names its reason in one field. The rest of it
  # (codes, request ids, stack traces) is noise next to that.
  parsed <- tryCatch(
    suppressWarnings(read_json_body(resp)),
    error = function(e) NULL
  )
  text <- json_error_message(parsed) %||% text
  # An HTML error page: drop scripts, styles and tags, keep the words. Plain
  # text keeps its angle brackets, as in "missing ')' at '<EOF>'".
  if (looks_like_html(resp, text)) {
    text <- gsub("(?is)<(script|style)\\b.*?</\\1>", " ", text, perl = TRUE)
    text <- gsub("<[^>]*>", " ", text)
  }
  text <- trimws(gsub("\\s+", " ", text))
  if (!nzchar(text)) {
    return(NULL)
  }
  truncate_text(redact_secrets(text, secrets), ERROR_EXCERPT_CHARS)
}

looks_like_html <- function(resp, text) {
  type <- tryCatch(httr2::resp_content_type(resp), error = function(e) NA)
  isTRUE(grepl("html", type, fixed = TRUE)) || grepl("^\\s*<", text)
}

# The first top-level message, error or detail string in a parsed JSON body.
json_error_message <- function(parsed) {
  if (!is.list(parsed)) {
    return(NULL)
  }
  for (field in c("message", "error", "detail")) {
    value <- parsed[[field]]
    if (is.character(value) && length(value) == 1L && nzchar(value)) {
      return(value)
    }
  }
  NULL
}

#' Perform a request and return the body as text
#'
#' The non-JSON counterpart to [perform()], for a source that ships a bulk flat
#' file rather than a per-record JSON API. The body lands in `data` as a single
#' string, so the envelope shape is the same either way and a caller does not
#' branch on which wrapper it used.
#'
#' The breaker rule is the same one: only a transport failure counts against the
#' host.
#'
#' @inheritParams perform
#'
#' @return An envelope whose `data` is a single string on success.
#'
#' @examples
#' breaker_reset()
#' req <- req_defaults(httr2::request("https://mock.test/genes.tsv"))
#'
#' httr2::with_mocked_responses(
#'   list(httr2::response(
#'     status_code = 200,
#'     body = charToRaw("gene\tscore\n")
#'   )),
#'   perform_text(req, "ClinGen")$data
#' )
#'
#' @export
perform_text <- function(req, source = "API", secret_query = NULL) {
  perform_with(req, source, read_text_body, secret_query)
}

# Assemble a GET request from a base URL, an optional path, and a query. Blank
# query values are dropped so a request never sends "param=" with nothing after
# it, which some sources treat as a filter on the empty string.
#
# A value with several elements, such as fields = c("symbol", "name"), is sent
# as one comma-separated parameter, the form MyGene.info and UniProt take.
# httr2 raises on it by default, and that error escaped get_json() as a
# condition (#61).
build_get <- function(base_url, path, query) {
  req <- httr2::request(base_url)
  if (!is.null(path)) {
    req <- httr2::req_url_path_append(req, path)
  }
  query <- drop_blank_params(query)
  if (length(query)) {
    req <- do.call(
      httr2::req_url_query,
      c(list(req), query, list(.multi = "comma"))
    )
  }
  req
}

# Query and form parameters with the blank ones removed, and the blank
# elements of a multi-valued one too.
drop_blank_params <- function(params) {
  if (length(params) == 0L) {
    return(params)
  }
  params <- lapply(params, drop_blank_elements)
  params[!vapply(params, is_blank, logical(1))]
}

# The blank elements of a multi-valued value, removed, so c("symbol", NA)
# sends "symbol" and not "symbol,NA".
drop_blank_elements <- function(x) {
  if (length(x) < 2L) {
    return(x)
  }
  x[!vapply(x, is_blank, logical(1))]
}

#' GET a JSON endpoint
#'
#' Assembles the request, applies [req_defaults()], performs it, and caches the
#' result if it succeeded.
#'
#' @param base_url The service's base URL.
#' @param path An optional path appended to `base_url`.
#' @param query A named list of query parameters. Blank values are dropped. A
#'   value with several elements, such as `fields = c("symbol", "name")`, is
#'   sent as one comma-separated parameter.
#' @param source A friendly label for the service.
#' @param timeout Seconds before the request is abandoned.
#' @param max_tries Total attempts, including the first.
#' @param headers A named list of headers, all marked sensitive.
#' @param throttle An optional throttle spec. See [req_defaults()].
#' @param secret_query A named list of query-string credentials, for a service
#'   that has no header form. Deliberately **not** part of the cache key, so it
#'   suits a credential that raises a rate limit and not one that changes the
#'   response. See [redact_secrets()].
#' @param ttl Seconds a cached success stays fresh. `NULL`, the default, means
#'   the configured lifetime from `BIOHTTP_CACHE_TTL`. See [cached()].
#' @param stale Whether an expired success is returned, with status `stale`,
#'   when its refresh meets an outage. See [cached()].
#' @param curl_options An optional named list of curl options, passed to
#'   [httr2::req_options()]. See [req_defaults()].
#'
#' @return An envelope. See [envelope()].
#'
#' @examples
#' # Mocked so the example runs offline. A real call drops the
#' # with_mocked_responses() wrapper.
#' cache_reset()
#' breaker_reset()
#'
#' httr2::with_mocked_responses(
#'   list(httr2::response(
#'     status_code = 200,
#'     headers = list(`content-type` = "application/json"),
#'     body = charToRaw('{"hits":[{"symbol":"BRCA1"}]}')
#'   )),
#'   get_json(
#'     "https://mygene.info/v3",
#'     path = "query",
#'     query = list(q = "BRCA1", species = "human"),
#'     source = "MyGene"
#'   )$data$hits[[1]]$symbol
#' )
#'
#' @export
get_json <- function(
  base_url,
  path = NULL,
  query = list(),
  source = "API",
  timeout = 15,
  max_tries = 3,
  headers = NULL,
  throttle = NULL,
  secret_query = NULL,
  ttl = NULL,
  stale = FALSE,
  curl_options = NULL
) {
  req <- build_get(base_url, path, query)
  req <- req_defaults(
    req,
    timeout,
    max_tries,
    headers,
    throttle,
    curl_options = curl_options
  )
  # req$url holds no secret, so neither does the key. That is the point: a
  # rate-limit credential must not partition the cache. See R/secrets.R.
  key <- cache_key(
    source,
    paste0("GET ", req$url),
    key_params(headers, curl_options)
  )
  cached_with(
    key,
    function() perform(req, source, secret_query),
    ttl,
    stale,
    host = url_host(req$url)
  )
}

#' POST a JSON body
#'
#' For a JSON or GraphQL POST. Caches on the URL and the body together, so two
#' different queries to the same endpoint do not collide.
#'
#' @param url The endpoint URL.
#' @param body A list, serialized as the JSON request body.
#' @inheritParams get_json
#'
#' @return An envelope. See [envelope()].
#'
#' @examples
#' cache_reset()
#' breaker_reset()
#'
#' httr2::with_mocked_responses(
#'   list(httr2::response(
#'     status_code = 200,
#'     headers = list(`content-type` = "application/json"),
#'     body = charToRaw('{"data":{"gene":{"gene_id":"ENSG00000012048"}}}')
#'   )),
#'   post_json(
#'     "https://gnomad.broadinstitute.org/api",
#'     body = list(query = "{ gene(gene_symbol: \"BRCA1\") { gene_id } }"),
#'     source = "gnomAD"
#'   )$data$data$gene$gene_id
#' )
#'
#' @export
post_json <- function(
  url,
  body,
  source = "API",
  timeout = 20,
  max_tries = 3,
  headers = NULL,
  throttle = NULL,
  secret_query = NULL,
  ttl = NULL,
  stale = FALSE,
  curl_options = NULL
) {
  req <- httr2::req_body_json(httr2::request(url), body)
  req <- req_defaults(
    req,
    timeout,
    max_tries,
    headers,
    throttle,
    curl_options = curl_options
  )
  key <- cache_key(
    source,
    paste0("POST ", url),
    key_params(headers, curl_options, body = body)
  )
  cached_with(
    key,
    function() perform(req, source, secret_query),
    ttl,
    stale,
    host = url_host(req$url)
  )
}

#' POST a form
#'
#' For an endpoint that takes its parameters as a form body
#' (`application/x-www-form-urlencoded`), such as NCBI E-utilities with an ID
#' list too long for a URL. Caches on the URL and the form together, like
#' [post_json()].
#'
#' Blank values are dropped, and a value with several elements, such as
#' `id = c("672", "7157")`, is sent as one comma-separated field.
#'
#' @param url The endpoint URL.
#' @param body A named list of form fields.
#' @inheritParams get_json
#'
#' @return An envelope, with the JSON body parsed into `data`. See
#'   [envelope()].
#'
#' @examples
#' cache_reset()
#' breaker_reset()
#'
#' httr2::with_mocked_responses(
#'   list(httr2::response(
#'     status_code = 200,
#'     headers = list(`content-type` = "application/json"),
#'     body = charToRaw('{"result":{"uids":["672","7157"]}}')
#'   )),
#'   post_form(
#'     "https://eutils.ncbi.nlm.nih.gov/entrez/eutils/esummary.fcgi",
#'     body = list(db = "gene", id = c("672", "7157"), retmode = "json"),
#'     source = "NCBI"
#'   )$data$result$uids
#' )
#'
#' @export
post_form <- function(
  url,
  body,
  source = "API",
  timeout = 20,
  max_tries = 3,
  headers = NULL,
  throttle = NULL,
  secret_query = NULL,
  ttl = NULL,
  stale = FALSE,
  curl_options = NULL
) {
  body <- drop_blank_params(body)
  req <- build_form(url, body)
  req <- req_defaults(
    req,
    timeout,
    max_tries,
    headers,
    throttle,
    curl_options = curl_options
  )
  key <- form_cache_key(source, url, body, headers, curl_options)
  cached_with(
    key,
    function() perform(req, source, secret_query),
    ttl,
    stale,
    host = url_host(req$url)
  )
}

# A form POST, with a multi-valued field sent as one comma-separated value, the
# same rule build_get() applies to a query.
build_form <- function(url, body) {
  do.call(
    httr2::req_body_form,
    c(list(httr2::request(url)), body, list(.multi = "comma"))
  )
}

# What goes in a wrapper's cache key besides the method and URL: the body,
# the headers, and the curl options. A curl option can change the answer, as
# range does, so a call with options never shares an entry with one without.
# A call without options keeps the key it had before curl_options existed.
key_params <- function(headers, curl_options = NULL, ...) {
  params <- list(...)
  # Single brackets, so a NULL headers is kept as an entry, as before.
  params["headers"] <- list(headers)
  if (length(curl_options) > 0) {
    params$curl_options <- curl_options
  }
  params
}

# Its own prefix, so a form and a JSON body with the same fields never share
# an entry: the two are different requests and can get different answers.
form_cache_key <- function(source, url, body, headers, curl_options = NULL) {
  cache_key(
    source,
    paste0("POST_FORM ", url),
    key_params(headers, curl_options, body = body)
  )
}

#' GET a text endpoint
#'
#' For a source that ships a bulk flat file, CSV or TSV, rather than a
#' per-record JSON API. Same timeout, retry, caching, and header redaction as
#' [get_json()]; the body comes back verbatim as a string in `data`.
#'
#' The success-only cache means the file is fetched once per URL and every later
#' lookup against it is served in process. A bulk table is usually worth keeping
#' longer than a per-record answer, so pass a `ttl` when the configured default
#' is too short for it.
#'
#' @inheritParams get_json
#'
#' @return An envelope whose `data` is a single string on success.
#'
#' @examples
#' cache_reset()
#' breaker_reset()
#'
#' httr2::with_mocked_responses(
#'   list(httr2::response(
#'     status_code = 200,
#'     body = charToRaw("gene\tclassification\nBRCA1\tDefinitive\n")
#'   )),
#'   get_text(
#'     "https://search.clinicalgenome.org",
#'     path = "kb/gene-validity/download",
#'     source = "ClinGen"
#'   )$data
#' )
#'
#' @export
get_text <- function(
  base_url,
  path = NULL,
  query = list(),
  source = "API",
  timeout = 30,
  max_tries = 3,
  headers = NULL,
  throttle = NULL,
  secret_query = NULL,
  ttl = NULL,
  stale = FALSE,
  curl_options = NULL
) {
  req <- build_get(base_url, path, query)
  req <- req_defaults(
    req,
    timeout,
    max_tries,
    headers,
    throttle,
    curl_options = curl_options
  )
  key <- cache_key(
    source,
    paste0("GET_TEXT ", req$url),
    key_params(headers, curl_options)
  )
  cached_with(
    key,
    function() perform_text(req, source, secret_query),
    ttl,
    stale,
    host = url_host(req$url)
  )
}
