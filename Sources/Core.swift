import Foundation
import SwiftUI
import AppKit
import CoreWLAN
import CoreLocation
import Security

// MARK: - Models
struct DLNAImageItem: Identifiable, Hashable {
  let id: String
  let title: String
  let captureDate: String?
  let lrgURL: URL?
  let smURL: URL?
  let tnURL: URL?
  let orgURL: URL?
}

struct DLNADateFolder: Identifiable, Hashable {
  let id: String
  let title: String

  var sortKey: Int {
    title.split(separator: "-").reduce(0) { ($0 * 100) + (Int($1) ?? 0) }
  }
}

struct DLNAContainer {
  let id: String
  let title: String
}

// MARK: - Image Saver
@MainActor
class ImageSaver: ObservableObject {
  @Published var isSaving = false
  @Published var lastMessage: String?

  func saveImage(item: DLNAImageItem) {
    // Prefer saving from orgURL -> lrgURL -> smURL in that order
    guard let sourceURL = item.orgURL ?? item.lrgURL ?? item.smURL else {
      lastMessage = "No URL available to save"
      return
    }

    // Extract filename from the URL; use a default if missing
    let suggestedName = sourceURL.lastPathComponent.isEmpty ? "image.jpg" : sourceURL.lastPathComponent

    let panel = NSSavePanel()
    panel.title = "Save Image"
    panel.nameFieldStringValue = suggestedName
    panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
    panel.allowedContentTypes = [.jpeg, .png, .rawImage, .image]
    panel.canCreateDirectories = true

    guard panel.runModal() == .OK, let destURL = panel.url else { return }

    isSaving = true
    lastMessage = nil

    Task {
      do {
        let (data, response) = try await URLSession.shared.data(from: sourceURL)
        // Check HTTP response status code
        if let httpResponse = response as? HTTPURLResponse,
           !(200...299).contains(httpResponse.statusCode) {
          throw URLError(.badServerResponse)
        }
        try data.write(to: destURL, options: .atomic)
        lastMessage = "✅ Saved: \(destURL.lastPathComponent)"
      } catch {
        lastMessage = "❌ Save failed: \(error.localizedDescription)"
      }
      isSaving = false
    }
  }
}

// MARK: - Camera Wi-Fi Auto Connect
/// While "Searching for camera..." is shown, watches for the camera's
/// DIRECT-* network and joins it.
///
/// Candidates must satisfy BOTH:
///   1. SSID starts with "DIRECT-", and
///   2. the SSID is in the interface's configured (remembered) network
///      profiles — i.e. it has been joined before and selecting it in
///      the Wi-Fi menu connects without asking for a password.
///
/// A never-joined DIRECT-* network (e.g. a printer's) is never even
/// attempted: it has no saved password, so `associate` cannot succeed,
/// and trying it only delays the real camera.  This configured-only
/// filter replaces the earlier "newly appeared since launch" rule,
/// whose job was telling the camera apart from other DIRECT-*
/// networks; as a side effect, a camera that is already on when the
/// app launches is now joined too.
///
/// Candidates are tried strongest-signal first, all in one pass.
/// A failed SSID is not blacklisted forever — it gets a short
/// cooldown and is retried on a later scan (the camera may still
/// have been booting).
///
/// Joining tries, in order: `passwordOverride`, the saved AirPort
/// password in the Keychain, then `nil` (already-known network).
/// Passing `nil` alone is unreliable on recent macOS for saved
/// networks, hence the Keychain step.
final class CameraWiFiWatcher: NSObject, CLLocationManagerDelegate {
  /// Password shown on the camera, if you want to supply it from code.
  /// Leave empty to use the Keychain / known-network path.
  var passwordOverride: String = ""

  private let locationManager = CLLocationManager()
  private var scanTask: Task<Void, Never>?
  private let lock = NSLock()
  private var lastAttemptAt: [String: Date] = [:]
  private let retryCooldown: TimeInterval = 15

  func start(onStatus: @escaping @MainActor (String) -> Void) {
    stop()
    lock.lock()
    lastAttemptAt = [:]
    lock.unlock()

    locationManager.delegate = self
    switch locationManager.authorizationStatus {
    case .notDetermined:
      // Without this, scan results have their SSIDs redacted on macOS 14+.
      locationManager.requestAlwaysAuthorization()
    case .denied, .restricted:
      Task { @MainActor in
        onStatus("Wi-Fi search needs Location permission to read network names (SSID)")
      }
    default:
      break
    }

    scanTask = Task.detached(priority: .utility) { [weak self] in
      while !Task.isCancelled {
        self?.scanOnce(onStatus: onStatus)
        try? await Task.sleep(for: .seconds(3))
      }
    }
  }

  func stop() {
    scanTask?.cancel()
    scanTask = nil
  }

  // Authorization may arrive after start(); the scan loop keeps running
  // and starts seeing real SSIDs as soon as it is granted.
  func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {}

  /// SSIDs of every network this Mac has joined before.
  /// `configuration()` returns nil on error; `networkProfiles` is an
  /// NSOrderedSet of CWNetworkProfile (order = auto-join order).
  private static func configuredSSIDs(of interface: CWInterface) -> Set<String> {
    guard let profiles = interface.configuration()?.networkProfiles else { return [] }
    return Set(profiles.array.compactMap { ($0 as? CWNetworkProfile)?.ssid })
  }

  private func scanOnce(onStatus: @escaping @MainActor (String) -> Void) {
    guard let interface = CWWiFiClient.shared().interface() else { return }

    // Already on a camera network — nothing to switch.
    if let current = interface.ssid(), current.hasPrefix("DIRECT-") { return }

    // If the configured list cannot be read, do not guess: attempting
    // unknown networks is exactly the failure this version removes.
    let known = Self.configuredSSIDs(of: interface)
    guard !known.isEmpty else { return }

    let networks: Set<CWNetwork>
    do {
      networks = try interface.scanForNetworks(withSSID: nil)
    } catch {
      return  // Transient scan failure; the next round retries.
    }

    // Without Location authorization every SSID is nil, so this is empty.
    let candidates = networks
      .filter { network in
        guard let ssid = network.ssid, ssid.hasPrefix("DIRECT-") else { return false }
        return known.contains(ssid)
      }
      .sorted { $0.rssiValue > $1.rssiValue }
    guard !candidates.isEmpty else { return }

    // Drop candidates still in their post-failure cooldown.
    lock.lock()
    let now = Date()
    let eligible = candidates.filter { network in
      guard let ssid = network.ssid, let last = lastAttemptAt[ssid] else { return true }
      return now.timeIntervalSince(last) >= retryCooldown
    }
    lock.unlock()
    guard !eligible.isEmpty else { return }

    for target in eligible {
      guard let ssid = target.ssid else { continue }
      lock.lock()
      lastAttemptAt[ssid] = Date()
      lock.unlock()

      Task { @MainActor in onStatus("Found \(ssid) — connecting…") }

      let password = !passwordOverride.isEmpty ? passwordOverride : Self.savedPassword(for: ssid)
      do {
        try interface.associate(to: target, password: password)
        Task { @MainActor in onStatus("Joined \(ssid) — waiting for camera…") }
        return
      } catch {
        continue  // Try the next known candidate in this same pass.
      }
    }

    if let first = eligible.first, let ssid = first.ssid {
      Task { @MainActor in
        onStatus("Found \(ssid), but joining failed — will retry")
      }
    }
  }

  private static func savedPassword(for ssid: String) -> String? {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: "AirPort Network Password",
      kSecAttrAccount as String: ssid,
      kSecReturnData as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var result: AnyObject?
    guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
          let data = result as? Data else { return nil }
    return String(data: data, encoding: .utf8)
  }
}

// MARK: - ViewModel
@MainActor
class DLNAViewModel: ObservableObject {
  @Published var dateFolders: [DLNADateFolder] = []
  @Published var images: [DLNAImageItem] = []
  @Published var isLoading = false
  @Published var statusMessage: String?   // replaces errorMessage for both info and errors
  @Published var errorMessage: String?

  private let client = DLNAClient()
  private let wifiWatcher = CameraWiFiWatcher()
  private var loadTask: Task<Void, Never>?

  func loadDates() {
    // Cancel any in-flight load (e.g. user pressed Retry while retrying)
    loadTask?.cancel()
    isLoading = true
    errorMessage = nil
    statusMessage = nil
    dateFolders = []
    images = []

    // While searching, join a DIRECT-* network that newly appears.
    // The watcher is stopped when runDateLoadLoop() returns below.
    wifiWatcher.start { [weak self] message in
      guard let self, self.isLoading else { return }
      self.statusMessage = message
    }

    loadTask = Task {
      await runDateLoadLoop()
      // A cancelled (superseded) load must not stop the new load's watcher.
      if !Task.isCancelled { wifiWatcher.stop() }
    }
  }

  func loadImages(in folder: DLNADateFolder) {
    wifiWatcher.stop()
    loadTask?.cancel()
    images = []
    isLoading = true
    errorMessage = nil
    statusMessage = "Loading \(folder.title)…"

    loadTask = Task {
      do {
        self.images = try await client.fetchImages(in: folder)
        self.isLoading = false
        self.statusMessage = nil
      } catch {
        guard !Task.isCancelled else { return }
        self.errorMessage = "Error: \(error.localizedDescription)\nPlease check your Wi-Fi connection."
        self.isLoading = false
      }
    }
  }

  private func runDateLoadLoop() async {
    while !Task.isCancelled {
      do {
        for try await folders in client.fetchDateFolderPages() {
          guard !Task.isCancelled else { break }
          self.dateFolders = Array(Set(self.dateFolders).union(folders))
            .sorted { $0.sortKey > $1.sortKey }
          // The newest page arrives first; do not make the user wait for older pages.
          self.isLoading = false
          self.statusMessage = nil
        }
        return

      } catch let error as NSError where error.code == NSURLErrorNotConnectedToInternet
                                      || error.code == NSURLErrorNetworkConnectionLost
                                      || error.code == NSURLErrorCannotConnectToHost {
        // The OS sees the camera network as "no internet" right after switching Wi-Fi.
        // Clear any stale images and wait briefly before retrying.
        self.dateFolders = []
        self.isLoading = true
        self.statusMessage = "Waiting for camera network…"
        try? await Task.sleep(for: .seconds(2))

      } catch {
        self.errorMessage = "Error: \(error.localizedDescription)\nPlease check your Wi-Fi connection."
        self.isLoading = false
        return
      }
    }
  }
}

// MARK: - View
struct ContentView: View {
  @StateObject private var viewModel = DLNAViewModel()
  @StateObject private var imageSaver = ImageSaver()

  let columns = [GridItem(.adaptive(minimum: 150), spacing: 10)]

  var body: some View {
    NavigationStack {
      VStack(spacing: 0) {
        // Save status banner
        if imageSaver.isSaving {
          HStack {
            ProgressView()
              .scaleEffect(0.7)
            Text("Saving...")
              .font(.caption)
          }
          .padding(.vertical, 6)
          .padding(.horizontal, 12)
          .background(Color.accentColor.opacity(0.15))
          .frame(maxWidth: .infinity)
        } else if let msg = imageSaver.lastMessage {
          Text(msg)
            .font(.caption)
            .padding(.vertical, 6)
            .padding(.horizontal, 12)
            .background(msg.hasPrefix("✅") ? Color.green.opacity(0.15) : Color.red.opacity(0.15))
            .frame(maxWidth: .infinity)
        }

        if viewModel.isLoading {
          ProgressView(viewModel.statusMessage ?? "Searching for camera...")
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let error = viewModel.errorMessage {
          VStack {
            Image(systemName: "exclamationmark.triangle.fill")
              .font(.largeTitle)
              .foregroundColor(.orange)
            Text(error)
              .multilineTextAlignment(.center)
              .padding()
            Button("Retry") { viewModel.loadDates() }
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
          if viewModel.dateFolders.count == 1, let folder = viewModel.dateFolders.first {
            DateImagesView(folder: folder, columns: columns, imageSaver: imageSaver)
          } else {
            List(viewModel.dateFolders) { folder in
              NavigationLink(folder.title) {
                DateImagesView(folder: folder, columns: columns, imageSaver: imageSaver)
              }
            }
          }
        }
      }
      .navigationTitle("NEX-6 Wireless Transfer")
      .toolbar {
        ToolbarItem(placement: .primaryAction) {
          Button(action: { viewModel.loadDates() }) {
            Image(systemName: "arrow.clockwise")
          }
        }
      }
    }
    .frame(minWidth: 400, minHeight: 100)
    .onAppear { viewModel.loadDates() }
  }
}

private struct DateImagesView: View {
  let folder: DLNADateFolder
  let columns: [GridItem]
  @ObservedObject var imageSaver: ImageSaver
  @StateObject private var viewModel = DLNAViewModel()

  var body: some View {
    Group {
      if viewModel.isLoading {
        ProgressView(viewModel.statusMessage ?? "Loading images...")
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else if let error = viewModel.errorMessage {
        VStack {
          Text(error).multilineTextAlignment(.center).padding()
          Button("Retry") { viewModel.loadImages(in: folder) }
        }
      } else {
        ImageGridView(images: viewModel.images, columns: columns, imageSaver: imageSaver)
      }
    }
    .navigationTitle(folder.title)
    .onAppear { viewModel.loadImages(in: folder) }
  }
}

private struct ImageGridView: View {
  let images: [DLNAImageItem]
  let columns: [GridItem]
  @ObservedObject var imageSaver: ImageSaver

  var body: some View {
    ScrollView {
      LazyVGrid(columns: columns, spacing: 10) {
        ForEach(images) { item in
          ImageThumbnailView(item: item, isSaving: imageSaver.isSaving) {
            imageSaver.saveImage(item: item)
          }
        }
      }
      .padding()
    }
  }
}

// MARK: - Thumbnail View
struct ImageThumbnailView: View {
  let item: DLNAImageItem
  let isSaving: Bool
  let onTap: () -> Void

  @State private var isHovered = false

  var body: some View {
    ZStack(alignment: .bottom) {
      AsyncImage(url: item.smURL) { phase in
        switch phase {
        case .empty:
          Color.gray.opacity(0.2)
        case .success(let image):
          image.resizable().aspectRatio(contentMode: .fit)
        case .failure:
          Color.red.opacity(0.2)
            .overlay(Text("Load failed").font(.caption))
        @unknown default:
          EmptyView()
        }
      }
      .frame(height: 120)

      // Hover overlay
      if isHovered {
        HStack(spacing: 4) {
          Image(systemName: "arrow.down.circle.fill")
          Text("Save")
            .font(.caption2).bold()
        }
        .foregroundColor(.white)
        .padding(.vertical, 4)
        .padding(.horizontal, 8)
        .background(Color.black.opacity(0.6))
        .clipShape(Capsule())
        .padding(.bottom, 6)
        .transition(.opacity)
      }
    }
    .cornerRadius(8)
    .overlay(
      RoundedRectangle(cornerRadius: 8)
        .stroke(isHovered ? Color.accentColor : Color.clear, lineWidth: 2)
    )
    .scaleEffect(isHovered ? 1.02 : 1.0)
    .animation(.easeOut(duration: 0.15), value: isHovered)
    .onHover { isHovered = $0 }
    .onTapGesture {
      guard !isSaving else { return }
      onTap()
    }
    .help("Click to save original-quality image")
    .disabled(isSaving)
  }
}

// MARK: - DLNA Client Logic
class DLNAClient: NSObject {
  let baseURLString = "http://10.0.0.1:64321"

  // Custom session with no timeout — waits indefinitely for the camera to respond
  private let session: URLSession = {
    let config = URLSessionConfiguration.default
    config.timeoutIntervalForRequest  = .infinity
    config.timeoutIntervalForResource = .infinity
    return URLSession(configuration: config)
  }()

  func fetchDateFolderPages() -> AsyncThrowingStream<[DLNADateFolder], Error> {
    AsyncThrowingStream { continuation in
      Task {
        do {
          let url = try await controlURL()
          guard let parent = try await findDateFolderParent(controlURL: url, objectID: "0") else {
            continuation.yield([])
            continuation.finish()
            return
          }

          let firstPage = parent.firstPage
          let lastPageStart = max(0, ((firstPage.totalMatches - 1) / 100) * 100)
          var pageStarts = Array(stride(from: 0, to: firstPage.totalMatches, by: 100))
          pageStarts.removeAll { $0 == lastPageStart || $0 == 0 }

          // The camera returns oldest first, so fetch the newest page before older pages.
          if lastPageStart == 0 {
            continuation.yield(dateFolders(from: firstPage))
          } else {
            let lastPage = try await browse(
              controlURL: url, objectID: parent.id, startingIndex: lastPageStart)
            continuation.yield(dateFolders(from: lastPage))
            continuation.yield(dateFolders(from: firstPage))
          }

          for startingIndex in pageStarts.reversed() {
            let page = try await browse(controlURL: url, objectID: parent.id, startingIndex: startingIndex)
            continuation.yield(dateFolders(from: page))
          }
          continuation.finish()
        } catch {
          continuation.finish(throwing: error)
        }
      }
    }
  }

  func fetchImages(in folder: DLNADateFolder) async throws -> [DLNAImageItem] {
    let result = try await browseAll(controlURL: try await controlURL(), objectID: folder.id)
    // ISO 8601 timestamps sort lexically, so this is oldest first.
    return result.items.sorted {
      let lhs = $0.captureDate ?? ""
      let rhs = $1.captureDate ?? ""
      return lhs == rhs ? $0.id < $1.id : lhs < rhs
    }
  }

  private func controlURL() async throws -> URL {
    let controlPath = try await getControlURL()
    guard let url = URL(string: controlPath.hasPrefix("http") ? controlPath : baseURLString + controlPath) else {
      throw URLError(.badURL)
    }
    return url
  }

  private func getControlURL() async throws -> String {
    guard let url = URL(string: "\(baseURLString)/DmsDesc.xml") else { throw URLError(.badURL) }
    let (data, _) = try await session.data(from: url)
    let parser = DeviceDescriptionParser(data: data)
    if let controlURL = parser.parse() {
      return controlURL
    } else {
      throw NSError(
        domain: "DLNA", code: 1, userInfo: [NSLocalizedDescriptionKey: "ContentDirectory not found"]
      )
    }
  }

  private struct DateFolderParent {
    let id: String
    let firstPage: BrowseResponseParser.Result
  }

  private func findDateFolderParent(controlURL: URL, objectID: String) async throws -> DateFolderParent? {
    let result = try await browse(controlURL: controlURL, objectID: objectID, startingIndex: 0)
    if !dateFolders(from: result).isEmpty {
      return DateFolderParent(id: objectID, firstPage: result)
    }
    for container in result.containers {
      if let parentID = try await findDateFolderParent(controlURL: controlURL, objectID: container.id) {
        return parentID
      }
    }
    return nil
  }

  private func dateFolders(from result: BrowseResponseParser.Result) -> [DLNADateFolder] {
    result.containers.compactMap { container in
      guard container.title.range(of: "^\\d{4}-\\d{1,2}-\\d{1,2}$", options: .regularExpression) != nil else {
        return nil
      }
      return DLNADateFolder(id: container.id, title: container.title)
    }
  }

  private func browseAll(controlURL: URL, objectID: String) async throws -> BrowseResponseParser.Result {
    var allResults = BrowseResponseParser.Result()
    var startingIndex = 0

    while true {
      let page = try await browse(
        controlURL: controlURL, objectID: objectID, startingIndex: startingIndex)
      allResults.items += page.items
      allResults.containers += page.containers

      guard page.numberReturned > 0 else { return allResults }
      startingIndex += page.numberReturned
      guard startingIndex < page.totalMatches else { return allResults }
    }
  }

  private func browse(controlURL: URL, objectID: String, startingIndex: Int) async throws -> BrowseResponseParser.Result {
    let soapBody = """
      <?xml version="1.0" encoding="utf-8"?>
      <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
        <s:Body>
          <u:Browse xmlns:u="urn:schemas-upnp-org:service:ContentDirectory:1">
            <ObjectID>\(objectID)</ObjectID>
            <BrowseFlag>BrowseDirectChildren</BrowseFlag>
            <Filter>*</Filter>
            <StartingIndex>\(startingIndex)</StartingIndex>
            <RequestedCount>100</RequestedCount>
            <SortCriteria></SortCriteria>
          </u:Browse>
        </s:Body>
      </s:Envelope>
      """

    var request = URLRequest(url: controlURL)
    request.httpMethod = "POST"
    request.httpBody = soapBody.data(using: .utf8)
    request.addValue("text/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
    request.addValue(
      "\"urn:schemas-upnp-org:service:ContentDirectory:1#Browse\"", forHTTPHeaderField: "SOAPAction"
    )

    let (data, _) = try await session.data(for: request)
    let parser = BrowseResponseParser(data: data)
    let result = parser.parse()

    return result
  }
}

// MARK: - XML Parsers
class DeviceDescriptionParser: NSObject, XMLParserDelegate {
  private let parser: XMLParser
  private var currentElement = "", tempControlURL = "", controlURL: String?
  private var foundServiceType = false

  init(data: Data) {
    self.parser = XMLParser(data: data)
    super.init()
    self.parser.delegate = self
  }
  func parse() -> String? {
    parser.parse()
    return controlURL
  }

  func parser(
    _ p: XMLParser, didStartElement e: String, namespaceURI n: String?, qualifiedName q: String?,
    attributes a: [String: String]
  ) {
    currentElement = e
    if e == "service" {
      foundServiceType = false
      tempControlURL = ""
    }
  }
  func parser(_ p: XMLParser, foundCharacters s: String) {
    if currentElement == "serviceType" && s.contains("ContentDirectory") { foundServiceType = true }
    if currentElement == "controlURL" {
      tempControlURL += s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
  }
  func parser(
    _ p: XMLParser, didEndElement e: String, namespaceURI n: String?, qualifiedName q: String?
  ) {
    if e == "service" && foundServiceType {
      controlURL = tempControlURL
      p.abortParsing()
    }
  }
}

class BrowseResponseParser: NSObject, XMLParserDelegate {
  struct Result {
    var items: [DLNAImageItem] = []
    var containers: [DLNAContainer] = []
    var numberReturned = 0
    var totalMatches = 0
  }
  private let parser: XMLParser
  private var resultString = "", inResult = false
  private var currentElement = "", numberReturnedString = "", totalMatchesString = ""

  init(data: Data) {
    self.parser = XMLParser(data: data)
    super.init()
    self.parser.delegate = self
  }
  func parse() -> Result {
    parser.parse()
    guard let data = resultString.data(using: .utf8) else { return Result() }
    var result = DIDLLiteParser(data: data).parse()
    result.numberReturned = Int(numberReturnedString) ?? result.items.count + result.containers.count
    result.totalMatches = Int(totalMatchesString) ?? result.numberReturned
    return result
  }

  func parser(
    _ p: XMLParser, didStartElement e: String, namespaceURI n: String?, qualifiedName q: String?,
    attributes a: [String: String]
  ) {
    currentElement = e
    if e == "Result" { inResult = true }
    if e == "NumberReturned" { numberReturnedString = "" }
    if e == "TotalMatches" { totalMatchesString = "" }
  }
  func parser(_ p: XMLParser, foundCharacters s: String) {
    if inResult { resultString += s }
    if currentElement == "NumberReturned" { numberReturnedString += s }
    if currentElement == "TotalMatches" { totalMatchesString += s }
  }
  func parser(
    _ p: XMLParser, didEndElement e: String, namespaceURI n: String?, qualifiedName q: String?
  ) { if e == "Result" { inResult = false } }
}

class DIDLLiteParser: NSObject, XMLParserDelegate {
  private let parser: XMLParser
  private var items: [DLNAImageItem] = [], containers: [DLNAContainer] = []
  private var currentElement = "", currentID = "", isImage = false
  private var currentContainerID: String?
  private var currentTitle = ""
  private var captureDate: String?
  private var currentCaptureDate = ""
  private var lrgURL: URL?, smURL: URL?, tnURL: URL?, orgURL: URL?
  private var currentResURL = ""

  init(data: Data) {
    self.parser = XMLParser(data: data)
    super.init()
    self.parser.delegate = self
  }
  func parse() -> BrowseResponseParser.Result {
    parser.parse()
    return BrowseResponseParser.Result(items: items, containers: containers)
  }

  func parser(
    _ p: XMLParser, didStartElement e: String, namespaceURI n: String?, qualifiedName q: String?,
    attributes a: [String: String]
  ) {
    currentElement = e
    if e == "container" {
      currentContainerID = a["id"]
      currentTitle = ""
    }
    if e == "item" {
      currentID = a["id"] ?? UUID().uuidString
      lrgURL = nil; smURL = nil; tnURL = nil; orgURL = nil
      captureDate = nil
      currentCaptureDate = ""
      currentResURL = ""
      isImage = false
    }
    if e == "res" { currentResURL = "" }
    if e == "dc:title" || e == "title" { currentTitle = "" }
    if e == "dc:date" || e == "date" { currentCaptureDate = "" }
  }
  func parser(_ p: XMLParser, foundCharacters s: String) {
    let str = s.trimmingCharacters(in: .whitespacesAndNewlines)
    if str.isEmpty { return }
    if currentElement == "upnp:class" || currentElement == "class" {
      if str.contains("image") { isImage = true }
    }
    if currentElement == "res" { currentResURL += str }
    if currentElement == "dc:title" || currentElement == "title" { currentTitle += str }
    if currentElement == "dc:date" || currentElement == "date" { currentCaptureDate += str }
  }
  func parser(
    _ p: XMLParser, didEndElement e: String, namespaceURI n: String?, qualifiedName q: String?
  ) {
    if e == "res", let url = URL(string: currentResURL) {
      let path = url.path.uppercased()
      if path.contains("/LRG_") { lrgURL = url }
      else if path.contains("/SM_") { smURL = url }
      else if path.contains("/TN_") { tnURL = url }
      else { orgURL = url }
    }
    if e == "dc:date" || e == "date" { captureDate = currentCaptureDate }
    if e == "container", let id = currentContainerID {
      containers.append(DLNAContainer(id: id, title: currentTitle))
      currentContainerID = nil
    }
    if e == "item" && isImage {
      items.append(
        DLNAImageItem(
          id: currentID, title: "", captureDate: captureDate, lrgURL: lrgURL, smURL: smURL,
          tnURL: tnURL, orgURL: orgURL))
    }
  }
}
