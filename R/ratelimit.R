# Per-host rate-limit ledger, separate from the circuit breaker.
#
# A 429 means "you asked too fast", not "the host is down". breaker.R already
# treats any HTTP response as reachable on purpose, so a 429 must never trip
# the breaker; that rule is correct and stays. But nothing paced the NEXT
# request either, so a rate-limited host got hit again at the same rate that
# just triggered the limit. This is the other half: a process-global pause
# per host, set from a 429 or 503's Retry-After (or a fallback when there is
# none) and honored before the next dispatch to that host.
#
# State is process-global, like the breaker, and self-expiring: once `now`
# passes `pause_until` the host is simply not paused, with no reset needed.

ratelimit <- new.env(parent = emptyenv())

# When each host's pause was last recorded, so a pause past the ceiling can be
# probed once it has held for the ceiling. See ratelimit_probe_due().
ratelimit_since <- new.env(parent = emptyenv())

ratelimit_default_pause <- function() {
  env_num("BIOHTTP_RATELIMIT_DEFAULT_PAUSE", 5)
}

# The first wait of the exponential backoff, for a retry the source gave no
# Retry-After for. It doubles with each try.
retry_base_pause <- function() {
  env_num("BIOHTTP_RETRY_BASE_PAUSE", 2)
}

# The longest pause a call waits out by itself. A source can send
# Retry-After: 3600, and in a Shiny app an hour of sleep is an hour of a
# frozen session. Past this the call returns rate_limited at once, with the
# requested wait in retry_after, and the caller decides what to do (#58).
ratelimit_max_pause <- function() {
  env_num("BIOHTTP_RATELIMIT_MAX_PAUSE", 60)
}

pause_too_long <- function(seconds) {
  isTRUE(seconds > ratelimit_max_pause())
}

# A 429, or a 503, which some sources send with a Retry-After of its own.
asked_to_slow_down <- function(r) {
  identical(r$status, "rate_limited") || isTRUE(r$http == 503L)
}

# Seconds left on a host's recorded pause, 0 when there is none.
ratelimit_remaining <- function(host, now = as.numeric(Sys.time())) {
  max((ratelimit[[host]] %||% -Inf) - now, 0)
}

# The envelope for a call not sent because the host's pause is past the
# ceiling. No request went out, so there is no HTTP code.
status_paused <- function(source, host, remaining) {
  status_rate_limited(
    source = source,
    http = NA_integer_,
    detail = sprintf(
      "%s asked for a pause of %.0f seconds, longer than the %.0f seconds BIOHTTP_RATELIMIT_MAX_PAUSE allows",
      host,
      remaining,
      ratelimit_max_pause()
    ),
    retry_after = remaining
  )
}

#' Record a pause for a host
#'
#' Sets how long the next dispatch to `host` should wait: from a 429 or
#' 503's `Retry-After` when one was sent, or a default pause (5 seconds,
#' `BIOHTTP_RATELIMIT_DEFAULT_PAUSE` to override) otherwise. A call only
#' extends an existing pause, never shortens one, so of several retryable
#' responses recorded from one batch, the longest asked-for wait wins.
#'
#' @param host A hostname, as returned by parsing a request URL.
#' @param retry_after Seconds to wait, usually from
#'   [httr2::resp_retry_after()]. `NULL` or `NA` falls back to the default
#'   pause.
#' @param now The current time in seconds since the epoch. Exposed so a test
#'   can drive the clock rather than sleep.
#'
#' @return The host's new `pause_until`, invisibly.
#'
#' @examples
#' ratelimit_reset()
#' ratelimit_record("rest.ensembl.org", retry_after = 5)
#' ratelimit_reset()
#'
#' @export
ratelimit_record <- function(
  host,
  retry_after = NULL,
  now = as.numeric(Sys.time())
) {
  pause <- if (is.null(retry_after) || is.na(retry_after) || retry_after <= 0) {
    ratelimit_default_pause()
  } else {
    retry_after
  }
  until <- now + pause
  existing <- ratelimit[[host]] %||% -Inf
  ratelimit[[host]] <- max(existing, until)
  ratelimit_since[[host]] <- now
  invisible(ratelimit[[host]])
}

#' Wait out a host's recorded pause
#'
#' A no-op when the host has no pause recorded, or the recorded one has
#' already elapsed. `sleep` is injectable so a test can assert the duration
#' asked for without actually waiting for it.
#'
#' This function waits for the whole pause, however long. [perform()] and the
#' batched calls check the pause first: one longer than
#' `BIOHTTP_RATELIMIT_MAX_PAUSE` (60 seconds by default) is not waited out,
#' and the call returns `rate_limited` with the remaining wait in
#' `retry_after`. Once such a pause has held for that long, the next call goes
#' out to see whether the host is back. A success clears the pause, and
#' another 429 or 503 records a new one.
#'
#' @param host A hostname.
#' @param now The current time in seconds since the epoch.
#' @param sleep The sleep function to call with the remaining seconds.
#'   Defaults to [Sys.sleep()].
#'
#' @return The number of seconds waited (`0` when there was nothing to wait
#'   for), invisibly.
#'
#' @examples
#' ratelimit_reset()
#' ratelimit_wait("rest.ensembl.org")
#'
#' @export
ratelimit_wait <- function(
  host,
  now = as.numeric(Sys.time()),
  sleep = Sys.sleep
) {
  until <- ratelimit[[host]] %||% -Inf
  remaining <- until - now
  if (remaining > 0) {
    sleep(remaining)
  }
  invisible(max(remaining, 0))
}

#' Clear all recorded pauses
#'
#' For tests, and for a manual "try again now" once a source's limiter is
#' known to have reset.
#'
#' @return `NULL`, invisibly.
#'
#' @examples
#' ratelimit_reset()
#'
#' @export
ratelimit_reset <- function() {
  rm(list = ls(ratelimit), envir = ratelimit)
  rm(list = ls(ratelimit_since), envir = ratelimit_since)
  invisible(NULL)
}

# A pause past the ceiling is not waited out, but it is not trusted for its
# whole length either. One 503 with Retry-After: 86400 from a maintenance page
# would otherwise hold every service on that host for a day, however soon it
# came back. Once the pause has held for the ceiling, the next call goes out
# as a probe: a success clears the pause, and another 429 or 503 records a new
# one, which holds for the ceiling again.
ratelimit_probe_due <- function(host, now = as.numeric(Sys.time())) {
  since <- ratelimit_since[[host]] %||% -Inf
  now - since >= ratelimit_max_pause()
}

# Drop a host's pause, after a probe the host answered without asking to slow
# down.
ratelimit_clear <- function(host) {
  if (exists(host, envir = ratelimit, inherits = FALSE)) {
    rm(list = host, envir = ratelimit)
  }
  if (exists(host, envir = ratelimit_since, inherits = FALSE)) {
    rm(list = host, envir = ratelimit_since)
  }
  invisible(NULL)
}
