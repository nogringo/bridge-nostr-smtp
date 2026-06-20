/// Backoff schedule for retrying temporary MIME-fetch failures (e.g. a Blossom
/// blob that is not available yet). After the last delay the email is failed.
const retryDelays = [
  Duration(minutes: 1),
  Duration(minutes: 5),
  Duration(minutes: 15),
  Duration(hours: 1),
  Duration(hours: 4),
  Duration(hours: 16),
];

/// How often the background loop checks the queue for due retries.
const retryPollInterval = Duration(seconds: 30);
