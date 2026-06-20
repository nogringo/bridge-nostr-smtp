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

/// Backoff schedule for phase B: the email is resolved locally (.eml on disk)
/// but the policy check (and, later, SMTP delivery) failed temporarily, so we
/// retry the decision/send without re-fetching from Blossom.
const deliveryRetryDelays = [
  Duration(seconds: 30),
  Duration(minutes: 2),
  Duration(minutes: 10),
  Duration(hours: 1),
  Duration(hours: 4),
];

/// How often the background loop checks the queue for due retries.
const retryPollInterval = Duration(seconds: 30);
