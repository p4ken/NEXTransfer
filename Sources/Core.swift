import Foundation
import SwiftUI
import AppKit
import CoreWLAN
import CoreLocation
import os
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

private let wifiLog = Logger(subsystem: "jp.p4ken.nex6-wireless-transfer", category: "wifi")

// MARK: - Camera reachability
/// Asks the camera directly instead of judging by SSID, so that a manual
/// join still works when macOS hides the SSID from this app.
func isCameraReachable() async -> Bool {
  var request = URLRequest(url: URL(string: "http://10.0.0.1:64321/DmsDesc.xml")!)
  request.timeoutInterval = 2
  request.cachePolicy = .reloadIgnoringLocalCacheData
  do {
    let (_, response) = try await URLSession.shared.data(for: request)
    let status = (response as? HTTPURLResponse)?.statusCode ?? -1
    wifiLog.debug("probe: HTTP \(status)")
    return status == 200
  } catch {
    let e = error as NSError
    wifiLog.debug("probe failed: \(e.domain, privacy: .public) \(e.code)")
    return false
  }
}

// MARK: - Camera Password Store
/// Keeps the password typed in the UI in the Keychain, one item per SSID.
enum CameraPasswordStore {
  private static func query(_ ssid: String) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: "jp.p4ken.nex6-wireless-transfer",
      kSecAttrAccount as String: ssid,
    ]
  }

  static func load(for ssid: String) -> String? {
    var request = query(ssid)
    request[kSecReturnData as String] = true
    var item: CFTypeRef?
    let status = SecItemCopyMatching(request as CFDictionary, &item)
    wifiLog.debug("keychain read: \(status)")
    guard status == errSecSuccess, let data = item as? Data else { return nil }
    return String(data: data, encoding: .utf8)
  }

  static func save(_ password: String, for ssid: String) -> Bool {
    SecItemDelete(query(ssid) as CFDictionary)
    var attributes = query(ssid)
    attributes[kSecValueData as String] = Data(password.utf8)
    return SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess
  }
}

// MARK: - Camera Wi-Fi Auto Connect
/// While the date list is loading, scans every 3 seconds and joins the
/// strongest remembered "DIRECT-" network.  If joining fails and no
/// password is saved, scanning stops and the UI asks for one.  With a
/// saved password it keeps retrying (the camera may just be off).
final class CameraWiFiWatcher: NSObject, CLLocationManagerDelegate {
  private let locationManager = CLLocationManager()
  private var scanTask: Task<Void, Never>?

  func start(
    onStatus: @escaping @MainActor (String) -> Void,
    onJoinFailed: @escaping @MainActor (_ ssid: String, _ needsPassword: Bool) -> Void
  ) {
    stop()

    locationManager.delegate = self
    let status = locationManager.authorizationStatus
    // 0: notDetermined, 1: restricted, 2: denied, 3: always, 4: whenInUse
    wifiLog.notice("start: location authorization = \(status.rawValue)")
    switch status {
    case .notDetermined:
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
        if let failedSSID = self?.scanOnce(onStatus: onStatus) {
          if Task.isCancelled { return }
          let needsPassword = CameraPasswordStore.load(for: failedSSID) == nil
          await onJoinFailed(failedSSID, needsPassword)
          if needsPassword { return }
        }
        try? await Task.sleep(for: .seconds(3))
      }
    }
  }

  func stop() {
    scanTask?.cancel()
    scanTask = nil
  }

  func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
    wifiLog.notice("location authorization changed: \(manager.authorizationStatus.rawValue)")
  }

  func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
    wifiLog.error("location error: \(error.localizedDescription, privacy: .public)")
  }

  /// Returns the SSID if joining it failed, otherwise nil.
  private func scanOnce(onStatus: @escaping @MainActor (String) -> Void) -> String? {
    guard let interface = CWWiFiClient.shared().interface() else {
      wifiLog.error("scan: no Wi-Fi interface")
      return nil
    }

    let current = interface.ssid()
    wifiLog.debug("scan: current SSID = \(current ?? "(nil)", privacy: .public)")
    if let current, current.hasPrefix("DIRECT-") { return nil }

    let profiles = interface.configuration()?.networkProfiles.array ?? []
    let profileSSIDs = profiles.compactMap { ($0 as? CWNetworkProfile)?.ssid }
    let knownDirect = Set(profileSSIDs.filter { $0.hasPrefix("DIRECT-") })
    wifiLog.debug(
      "scan: profiles = \(profiles.count), with SSID = \(profileSSIDs.count), DIRECT- = \(knownDirect.count)")
    guard !knownDirect.isEmpty else {
      wifiLog.error("scan: no remembered DIRECT- network is visible to this app")
      Task { @MainActor in onStatus("No saved DIRECT- network found — join the camera manually") }
      return nil
    }

    let networks: Set<CWNetwork>
    do {
      networks = try interface.scanForNetworks(withSSID: nil)
    } catch {
      let e = error as NSError
      wifiLog.error("scan failed: \(e.domain, privacy: .public) \(e.code)")
      return nil
    }

    let named = networks.filter { !($0.ssid ?? "").isEmpty }
    wifiLog.debug("scan: networks = \(networks.count), with SSID = \(named.count)")
    if !networks.isEmpty && named.isEmpty {
      wifiLog.error("scan: all SSIDs are hidden — Location permission is not effective")
      Task { @MainActor in
        onStatus("macOS is hiding network names — check Location permission, or join manually")
      }
      return nil
    }

    let candidates = named
      .filter { knownDirect.contains($0.ssid ?? "") }
      .sorted { $0.rssiValue > $1.rssiValue }
    guard let target = candidates.first, let ssid = target.ssid else {
      wifiLog.debug("scan: camera network not in range")
      return nil
    }

    wifiLog.notice("joining \(ssid, privacy: .public)")
    Task { @MainActor in onStatus("Found \(ssid) — connecting…") }

    // nil leaves it to the system's saved password.
    let password = CameraPasswordStore.load(for: ssid)
    wifiLog.notice("password supplied by app: \(password != nil)")
    do {
      try interface.associate(to: target, password: password)
    } catch let e as NSError {
      wifiLog.error("associate failed: \(e.domain, privacy: .public) \(e.code)")
      // -3900 (tmpErr): the join often completes in the background.
      var joined = false
      if e.domain == "com.apple.wifi.apple80211API.error" && e.code == -3900 {
        for _ in 0..<10 where !joined {
          Thread.sleep(forTimeInterval: 0.5)
          joined = interface.ssid() == ssid
        }
      }
      guard joined else { return ssid }
    }
    wifiLog.notice("joined \(ssid, privacy: .public)")
    Task { @MainActor in onStatus("Joined \(ssid) — waiting for camera…") }
    return nil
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
  @Published var passwordSSID: String?   // non-nil while asking for the password
  @Published var passwordInput = ""
  @Published var failedSSID: String?     // join failed, but a password is saved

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
    passwordSSID = nil
    passwordInput = ""
    failedSSID = nil

    // While searching, join a configured DIRECT-* network (the camera).
    // The watcher is stopped when runDateLoadLoop() returns below.
    wifiWatcher.start(
      onStatus: { [weak self] message in
        guard let self, self.isLoading else { return }
        self.statusMessage = message
      },
      onJoinFailed: { [weak self] ssid, needsPassword in
        guard let self, self.isLoading else { return }
        if needsPassword {
          self.passwordSSID = ssid
        } else {
          self.failedSSID = ssid
          self.statusMessage = "Could not join \(ssid). Is the camera on? Retrying…"
        }
      })

    loadTask = Task {
      await runDateLoadLoop()
      // A cancelled (superseded) load must not stop the new load's watcher.
      if !Task.isCancelled { wifiWatcher.stop() }
    }
  }

  /// For when the saved password is no longer right.
  func changePassword() {
    wifiWatcher.stop()
    passwordSSID = failedSSID
  }

  /// An empty input just retries with what is already saved.
  func submitPassword() {
    guard let ssid = passwordSSID else { return }
    if !passwordInput.isEmpty, !CameraPasswordStore.save(passwordInput, for: ssid) {
      passwordSSID = nil
      isLoading = false
      errorMessage = "Could not save the password to the Keychain."
      loadTask?.cancel()
      return
    }
    loadDates()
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
      // Wait until the camera answers, however the network was joined.
      if !(await isCameraReachable()) {
        try? await Task.sleep(for: .seconds(1))
        continue
      }
      passwordSSID = nil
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

        if let ssid = viewModel.passwordSSID {
          VStack(spacing: 12) {
            Text("Could not join \(ssid)")
              .font(.headline)
            Text("Enter the password shown on the camera.")
            SecureField("Password", text: $viewModel.passwordInput)
              .textFieldStyle(.roundedBorder)
              .frame(maxWidth: 240)
              .onSubmit { viewModel.submitPassword() }
            Button("Connect") { viewModel.submitPassword() }
          }
          .padding()
          .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if viewModel.isLoading {
          VStack {
            ProgressView(viewModel.statusMessage ?? "Searching for camera...")
            if viewModel.failedSSID != nil {
              Button("Change password…") { viewModel.changePassword() }
            }
          }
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

  // Not @State: its macro plugin ships only with Xcode on the macOS 27 SDK.
  private var hoverState = State(initialValue: false)
  private var isHovered: Bool {
    get { hoverState.wrappedValue }
    nonmutating set { hoverState.wrappedValue = newValue }
  }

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
