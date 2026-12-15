# Every test starts from a clean process-global state. The breaker and the cache
# are both singletons by design, so without this a test that trips the breaker
# would silently change the answer for whatever runs next.
withr::local_envvar(
  BIOHTTP_CACHE_DIR = withr::local_tempdir(.local_envir = teardown_env()),
  BIOHTTP_CACHE_SALT = "test-salt",
  BIOHTTP_CACHE_DISK = "",
  BIOHTTP_CALLER_IDENTITY = "",
  BIOHTTP_CALLER_VERSION = "",
  BIOHTTP_CONTACT_EMAIL = "",
  BIOHTTP_CONTACT_URL = "",
  # A 429 with no Retry-After records this pause for the next call to the
  # host. The default of 5 seconds would make the suite slow for no gain.
  BIOHTTP_RATELIMIT_DEFAULT_PAUSE = "0.01",
  # The same for the backoff before retrying a failure.
  BIOHTTP_RETRY_BASE_PAUSE = "0.01",
  .local_envir = teardown_env()
)

breaker_reset()
cache_reset()
ratelimit_reset()
