# Per-host transport dispatch counters.
#
# The retry paths can send several requests for one call, and a caller running
# a large fan-out (hundreds of chunks against one host) has no other way to see
# how many requests that actually became, whether a rate limiter engaged, or
# how much the cache saved, without instrumenting the call site itself.
#
# This is diagnostic only: nothing in the package reads it back to make a
# decision, so it is safe to poll after a run, or reset before one to isolate
# a single call's counts.

transport_stats_env <- new.env(parent = emptyenv())

STATS_COUNTS <- c("dispatched", "retried", "rate_limited", "cache_hits")

transport_stats_record <- function(
  host,
  dispatched = 0L,
  retried = 0L,
  rate_limited = 0L,
  cache_hits = 0L
) {
  cur <- transport_stats_env[[host]] %||%
    stats::setNames(as.list(integer(length(STATS_COUNTS))), STATS_COUNTS)
  transport_stats_env[[host]] <- list(
    dispatched = cur$dispatched + as.integer(dispatched),
    retried = cur$retried + as.integer(retried),
    rate_limited = cur$rate_limited + as.integer(rate_limited),
    cache_hits = cur$cache_hits + as.integer(cache_hits)
  )
  invisible(transport_stats_env[[host]])
}

#' How many requests went out, per host
#'
#' Counts per host since the process started or the last
#' [transport_stats_reset()], for single calls and batches alike.
#'
#' \describe{
#'   \item{`dispatched`}{Requests sent, retries included.}
#'   \item{`retried`}{How many of those were a retry, not a first attempt.}
#'   \item{`rate_limited`}{Results that came back `rate_limited`. A batch
#'     counts each pass; a single call counts its final result, since httr2
#'     retries inside the call.}
#'   \item{`cache_hits`}{Calls the cache answered, so nothing was sent.
#'     Counted by the wrappers, such as [get_json()] and [get_json_many()],
#'     and not by [cached()] called directly, which does not know the host.}
#' }
#'
#' @return A data frame with one row per host: `host`, `dispatched`,
#'   `retried`, `rate_limited`, `cache_hits`. Zero rows when nothing has been
#'   counted yet.
#'
#' @examples
#' transport_stats_reset()
#' transport_stats()
#'
#' @export
transport_stats <- function() {
  hosts <- ls(transport_stats_env)
  if (length(hosts) == 0) {
    return(data.frame(
      host = character(),
      dispatched = integer(),
      retried = integer(),
      rate_limited = integer(),
      cache_hits = integer(),
      stringsAsFactors = FALSE
    ))
  }
  rows <- lapply(hosts, function(h) {
    s <- transport_stats_env[[h]]
    data.frame(
      host = h,
      dispatched = s$dispatched,
      retried = s$retried,
      rate_limited = s$rate_limited,
      cache_hits = s$cache_hits,
      stringsAsFactors = FALSE
    )
  })
  do.call(rbind, rows)
}

#' Clear the request counts
#'
#' @return `NULL`, invisibly.
#'
#' @examples
#' transport_stats_reset()
#'
#' @export
transport_stats_reset <- function() {
  rm(list = ls(transport_stats_env), envir = transport_stats_env)
  invisible(NULL)
}
