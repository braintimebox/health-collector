import Foundation

/// The diagnostics report as a file, for a user who has to send it somewhere.
///
/// The screen could already copy the text to the pasteboard (G-11). A file is a
/// different requirement: it survives a phone-to-laptop transfer, keeps a name
/// that says what it is and when it was taken, and can be attached to a message
/// without the user retyping anything.
///
/// Two rules, both enforced here rather than trusted to the caller:
///
/// 1. **No secrets leave the device.** The token is never put into the text to
///    begin with, and `redacted(_:)` is the second line of defence: any
///    credential-shaped key/value pair (`token=…`, `authorization: …`,
///    `Bearer …`) is replaced before the bytes are written. A diagnostic file
///    pasted into a chat is the normal way a token leaks.
/// 2. **Nothing is claimed that was not measured.** The header states what the
///    file contains and what it does not; the body is the runtime's own text,
///    which is built from stored state only.
///
/// The writing side is Foundation-only and lives in the core so it can be tested
/// without a device: `swift test` on CI exercises these cases, and the phone's
/// button is a thin call into them.
public enum DiagnosticsReport {

    public static let filePrefix = "healthcollector-diagnostics"

    /// Words that identify a credential key.
    private static let credentialWords = [
        "token", "secret", "password", "passwd", "authorization", "auth",
        "bearer", "credential", "apikey", "api_key", "access_key", "private_key",
    ]

    /// Values that are already safe to publish. They are status words, not
    /// secrets, and redacting them would make the report useless for the one
    /// question it answers: is a token stored, and could it be read?
    private static let safeValues: Set<String> = [
        "", "-", "none", "never", "true", "false", "present", "absent",
        "unreadable", "unavailable", "unknown", "not set", "not configured",
        "stored", "missing",
    ]

    /// Words that name an authentication scheme, not a credential. After an
    /// `authorization` key the value begins with one of these, so redacting the
    /// next chunk blindly would hide the scheme word and leave the token readable.
    private static let authSchemeWords: Set<String> = ["bearer", "basic", "digest", "token"]

    /// `healthcollector-diagnostics-20261129-193500.txt`, UTC so two files taken
    /// in one session sort in the order they were produced.
    public static func fileName(now: Date) -> String {
        "\(filePrefix)-\(stamp(now)).txt"
    }

    /// What the file says about itself. Written first so a forwarded file cannot
    /// be mistaken for a measurement export.
    public static func header(now: Date) -> String {
        """
        HEALTH COLLECTOR DIAGNOSTICS
        Generated: \(stamp(now))Z
        Contents: queue and delivery counts, timestamps, app and API versions, the
        server host, and the background-delivery answer per type.
        Not contained: the server token, any request body, and any measurement value.
        """
    }

    /// Replaces credential values and bearer tokens with `<redacted>`.
    ///
    /// Deliberately blunt: it would rather redact a harmless line than let one
    /// secret through, and `safeValues` is the only allowlist it keeps.
    public static func redacted(_ text: String) -> String {
        text
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { redactLine(String($0)) }
            .joined(separator: "\n")
    }

    /// Writes the report atomically and returns the file to hand to a share sheet.
    @discardableResult
    public static func write(_ body: String, to directory: URL, now: Date) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(fileName(now: now), isDirectory: false)
        let text = header(now: now) + "\n\n" + redacted(body) + "\n"
        // Atomic: a half-written file that still opens is worse than none, because
        // it looks like the whole report.
        try Data(text.utf8).write(to: url, options: .atomic)
        return url
    }

    // MARK: - Internals

    private static func stamp(_ now: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: now)
    }

    /// Works on whitespace-separated chunks rather than on the line's first
    /// `key=value`: a secret can also sit inside an error string
    /// (`last_error=HTTP 401: token=abc expired`), and checking only the leading
    /// key would let it through because that key is harmless.
    ///
    /// A chunk that is a bare credential key with nothing after it, such as
    /// `api_key=`, hands the next chunk to the redactor — otherwise the `key: value`
    /// spelling, which is the one a human writes, would leak the value.
    private static func redactLine(_ line: String) -> String {
        let chunks = redactBearer(line)
            .split(separator: " ", omittingEmptySubsequences: false)
            .map(String.init)
        var out: [String] = []
        var redactNext = false
        for chunk in chunks {
            if redactNext, !chunk.isEmpty {
                if authSchemeWords.contains(chunk.lowercased()) {
                    // `authorization: Bearer <token>` — the scheme is not the secret.
                    out.append(chunk)
                    continue
                }
                out.append("<redacted>")
                redactNext = false
                continue
            }
            let (text, carriesValueInNextChunk) = redactChunk(chunk)
            out.append(text)
            redactNext = carriesValueInNextChunk
        }
        return out.joined(separator: " ")
    }

    /// Returns the redacted chunk and whether its value lives in the next chunk.
    private static func redactChunk(_ chunk: String) -> (String, Bool) {
        guard let separator = firstSeparator(in: chunk) else { return (chunk, false) }
        let key = chunk[chunk.startIndex..<separator.index].lowercased()
        let valueStart = chunk.index(after: separator.index)
        let value = String(chunk[valueStart...])
        let isCredentialKey = credentialWords.contains { key.contains($0) }
        guard isCredentialKey else {
            // The key is harmless, but its value can still hold a pair:
            // `last_error=token:abc` is one chunk with a secret inside it.
            let (nested, nestedPending) = redactChunk(value)
            if nested != value {
                return (String(chunk[..<valueStart]) + nested, nestedPending)
            }
            return (chunk, false)
        }
        if value.trimmingCharacters(in: .whitespaces).isEmpty {
            return (chunk, true)
        }
        // `token_state=present` keeps its value: it names a state, not a secret.
        if safeValues.contains(value.trimmingCharacters(in: .whitespaces).lowercased()) {
            return (chunk, false)
        }
        return (String(chunk[..<valueStart]) + "<redacted>", false)
    }

    /// The first `=` or `:` that is not part of a scheme like `https://`.
    private static func firstSeparator(in line: String) -> (index: String.Index, at: Int)? {
        guard let equals = line.firstIndex(of: "=") else {
            guard let colon = line.firstIndex(of: ":") else { return nil }
            // `https://host` is a value, not a key/value pair.
            if line[colon...].hasPrefix("://") { return nil }
            return (colon, line.distance(from: line.startIndex, to: colon))
        }
        if let colon = line.firstIndex(of: ":"),
           line.distance(from: line.startIndex, to: colon) < line.distance(from: line.startIndex, to: equals) {
            if line[colon...].hasPrefix("://") { return (equals, line.distance(from: line.startIndex, to: equals)) }
            return (colon, line.distance(from: line.startIndex, to: colon))
        }
        return (equals, line.distance(from: line.startIndex, to: equals))
    }

    private static func redactBearer(_ line: String) -> String {
        let marker = "bearer "
        var result = line
        var searchStart = result.startIndex
        while let range = result.range(of: marker, options: [.caseInsensitive], range: searchStart..<result.endIndex) {
            let valueStart = range.upperBound
            var valueEnd = valueStart
            while valueEnd < result.endIndex, !result[valueEnd].isWhitespace {
                valueEnd = result.index(after: valueEnd)
            }
            let value = String(result[valueStart..<valueEnd])
            if value.isEmpty || value == "<redacted>" {
                searchStart = valueEnd
                continue
            }
            result.replaceSubrange(valueStart..<valueEnd, with: "<redacted>")
            searchStart = result.index(valueStart, offsetBy: "<redacted>".count)
        }
        return result
    }
}
