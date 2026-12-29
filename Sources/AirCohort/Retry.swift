import Foundation

/// Response classes of a sent batch.
enum SendOutcome: Equatable {
  case success
  /// Network error, 408, 429, or 5xx. Backoff, then resend the same batch.
  case retry(retryAfter: TimeInterval?)
  /// 413. Split the batch in half.
  case split
  /// 401 `identity_token_invalid` or `identity_token_expired`.
  case identityToken
  /// 400. Drop the batch and count it.
  case drop
  /// 401 `unauthorized` or 403. Pause; retry once per hour.
  case pause

  static func classify(status: Int, body: Data, headers: [String: String], now: Date) -> SendOutcome {
    switch status {
    case 200 ..< 300: return .success
    case 400: return .drop
    case 401:
      let code = (JSON.decode([String: JSONValue].self, from: body)?["error"]).flatMap { value -> String? in
        if case let .string(code) = value { return code }
        return nil
      }
      if let code, code.hasPrefix("identity_token_") { return .identityToken }
      return .pause
    case 403: return .pause
    case 413: return .split
    default:
      // 408, 429 and 5xx retry. Other statuses (for example 404 while the route rolls out)
      // keep the queue and back off rather than drop data.
      return .retry(retryAfter: retryAfter(headers["retry-after"], now: now))
    }
  }

  static func retryAfter(_ value: String?, now: Date) -> TimeInterval? {
    guard let value = value?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
    if let seconds = TimeInterval(value), seconds >= 0 { return seconds }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: "GMT")
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
    guard let date = formatter.date(from: value) else { return nil }
    return max(0, date.timeIntervalSince(now))
  }
}

enum Backoff {
  /// Full jitter: a uniform delay in `[0, min(cap, base × 2ⁿ)]`, where n is the zero-based retry count.
  /// `Retry-After` overrides the delay when larger.
  static func delay(
    attempt: Int,
    retryAfter: TimeInterval?,
    random: (ClosedRange<Double>) -> Double
  ) -> TimeInterval {
    let exponent = min(max(attempt, 0), 30)
    let ceiling = min(Limits.backoffCap, Limits.backoffBase * pow(2, Double(exponent)))
    let jittered = random(0 ... ceiling)
    if let retryAfter, retryAfter > jittered { return retryAfter }
    return jittered
  }
}
