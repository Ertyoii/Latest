import Foundation

/// The catalog lookup supplies a display version. The Mac product page also
/// supplies the version-specific offer that CommerceKit needs for an update.
struct AppStoreUpdateOffer: Sendable {
  let buyParameters: String

  @concurrent
  static func fetch(
    pageURL: URL, itemIdentifier: UInt64, bundleIdentifiers: [String], version: String,
    session: URLSession = .shared
  ) async -> Self? {
    guard var components = URLComponents(url: pageURL, resolvingAgainstBaseURL: false),
      components.host == "apps.apple.com", components.port == nil,
      components.user == nil, components.password == nil,
      pageURL.lastPathComponent == "id\(itemIdentifier)"
    else { return nil }
    components.scheme = "https"
    components.queryItems = [URLQueryItem(name: "platform", value: "mac")]
    components.fragment = nil
    guard let url = components.url else { return nil }
    var request = URLRequest(
      url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
    request.httpShouldHandleCookies = false
    guard
      let (data, response) = try? await session.data(
        for: request, maximumResponseSize: 4 * 1024 * 1024),
      !Task.isCancelled, (response as? HTTPURLResponse)?.statusCode == 200,
      response.url?.isHTTPSWithoutCredentials == true, response.url?.host == "apps.apple.com",
      response.url?.port == nil,
      response.url?.lastPathComponent == url.lastPathComponent
    else { return nil }
    return Self(
      html: data, itemIdentifier: itemIdentifier, bundleIdentifiers: bundleIdentifiers,
      version: version)
  }

  init?(html: Data, itemIdentifier: UInt64, bundleIdentifiers: [String], version: String) {
    let text = String(decoding: html, as: UTF8.self)
    guard
      let script = text.range(
        of: #"<script\b[^>]*\bid\s*=\s*["']serialized-server-data["'][^>]*>"#,
        options: .regularExpression),
      let end = text[script.upperBound...].range(of: "</script>"),
      let root = try? JSONSerialization.jsonObject(
        with: Data(text[script.upperBound..<end.lowerBound].utf8)) as? [String: Any],
      let pages = root["data"] as? [[String: Any]],
      let page = pages.first?["data"] as? [String: Any],
      let lockup = page["lockup"] as? [String: Any],
      lockup["adamId"] as? String == String(itemIdentifier),
      let bundleID = lockup["bundleId"] as? String, bundleIdentifiers.contains(bundleID),
      let metrics = page["pageMetrics"] as? [String: Any],
      let fields = metrics["pageRenderFields"] as? [String: Any],
      fields["platformContext"] as? String == "mac",
      Self.latestVersion(in: page) == version,
      let externalID = page["externalVersionIdentifier"] as? UInt64, externalID > 0,
      let parameters = page["updateBuyParams"] as? String
    else { return nil }

    // Only forward the exact zero-price update fields, in Apple's original order.
    let expected = [
      "productType=C", "price=0", "salableAdamId=\(itemIdentifier)", "pricingParameters=SWUPD",
      "pg=default", "appExtVrsId=\(externalID)",
    ]
    guard parameters.components(separatedBy: "&").sorted() == expected.sorted() else { return nil }
    self.buyParameters = parameters
  }

  private static func latestVersion(in page: [String: Any]) -> String? {
    // The first history entry has a bare version, without a localized "Version" prefix.
    guard let shelves = page["shelfMapping"] as? [String: Any],
      let recent = shelves["mostRecentVersion"] as? [String: Any],
      let action = recent["seeAllAction"] as? [String: Any],
      let history = action["pageData"] as? [String: Any],
      let sections = history["shelves"] as? [[String: Any]],
      let entries = sections.first?["items"] as? [[String: Any]]
    else { return nil }
    return entries.first?["primarySubtitle"] as? String
  }
}
