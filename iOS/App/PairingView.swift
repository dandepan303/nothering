import AVFoundation
import SwiftUI
import VisionKit

/// Pairs the iPhone with a Mac by scanning the code the Mac shows: Nothering Link's
/// Pair iPhone… makes a key and puts it on the screen as a QR code, and the camera reads it
/// here. The key crosses from one screen to one camera and nothing else.
struct PairingView: View {
  let controller: ProxyController
  @Environment(\.dismiss) private var dismiss
  @Environment(\.openURL) private var openURL
  @State private var camera = AVCaptureDevice.authorizationStatus(for: .video)
  @State private var problem: LocalizedStringKey?
  /// What was last read, so a code that stays in view isn't tried over and over.
  @State private var lastRead: String?
  @State private var paired: PeerPairing?

  var body: some View {
    NavigationStack {
      VStack(spacing: 16) {
        Text("On your Mac, open Nothering Link, choose Pair iPhone…, and point the camera at the code it shows.")
          .font(.subheadline)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
          .padding(.horizontal)

        viewfinder
          .frame(maxWidth: .infinity)
          .aspectRatio(1, contentMode: .fit)
          .clipShape(.rect(cornerRadius: 24, style: .continuous))
          .padding(.horizontal)

        if let problem {
          Label(problem, systemImage: "exclamationmark.triangle.fill")
            .font(.footnote)
            .foregroundStyle(.orange)
            .multilineTextAlignment(.center)
            .padding(.horizontal)
        }
        Spacer(minLength: 0)
      }
      .padding(.top, 8)
      .navigationTitle("Pair with a Mac")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") { dismiss() }
        }
      }
      .sensoryFeedback(.success, trigger: paired)
      .task {
        if camera == .notDetermined {
          camera = await AVCaptureDevice.requestAccess(for: .video) ? .authorized : .denied
        }
      }
    }
  }

  @ViewBuilder
  private var viewfinder: some View {
    if let paired {
      Notice(symbol: "checkmark.circle.fill", tint: .green, text: paired.name.isEmpty ? "Paired" : "Paired with \(paired.name)")
    } else if camera == .authorized, DataScannerViewController.isSupported, DataScannerViewController.isAvailable {
      CodeScanner { read($0) }
    } else if camera == .notDetermined {
      Notice(symbol: "camera", tint: .secondary, text: "Waiting for the camera…")
    } else if camera == .authorized {
      Notice(symbol: "camera.fill", tint: .secondary, text: "This iPhone's camera can't scan codes right now.")
    } else {
      VStack(spacing: 12) {
        Notice(symbol: "camera.fill", tint: .secondary, text: "Nothering needs the camera to read the code on your Mac.")
        Button("Open Settings") {
          openURL(URL(string: UIApplication.openSettingsURLString)!)
        }
      }
    }
  }

  /// Whatever QR code comes into view. Only a pairing code of this version pairs.
  private func read(_ text: String) {
    guard paired == nil, text != lastRead else { return }
    lastRead = text
    do {
      paired = try controller.pair(withCode: text)
      problem = nil
      Task {
        try? await Task.sleep(for: .seconds(1.2))
        dismiss()
      }
    } catch PeerPairing.Unreadable.notAPairing {
      problem = "That isn't a pairing code. Scan the one Nothering Link shows after you choose Pair iPhone…"
    } catch PeerPairing.Unreadable.otherVersion {
      problem = "That code is from another version of Nothering Link. Update the app on the iPhone and on the Mac, then pair again."
    } catch is PeerPairing.Unreadable {
      problem = "The code couldn't be read. Hold the iPhone steady and try again."
    } catch {
      problem = LocalizedStringKey(error.localizedDescription)
    }
  }
}

private struct Notice: View {
  let symbol: String
  let tint: Color
  let text: LocalizedStringKey

  var body: some View {
    VStack(spacing: 12) {
      Image(systemName: symbol)
        .font(.system(size: 44))
        .foregroundStyle(tint)
      Text(text)
        .font(.callout)
        .multilineTextAlignment(.center)
    }
    .padding(24)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(.fill.tertiary)
  }
}

/// The system's code scanner, looking for QR codes only.
private struct CodeScanner: UIViewControllerRepresentable {
  let onRead: (String) -> Void

  func makeCoordinator() -> Coordinator {
    Coordinator(onRead: onRead)
  }

  func makeUIViewController(context: Context) -> DataScannerViewController {
    let scanner = DataScannerViewController(
      recognizedDataTypes: [.barcode(symbologies: [.qr])],
      qualityLevel: .balanced,
      recognizesMultipleItems: false,
      isHighFrameRateTrackingEnabled: false,
      isGuidanceEnabled: false,
      isHighlightingEnabled: true
    )
    scanner.delegate = context.coordinator
    return scanner
  }

  func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {
    context.coordinator.onRead = onRead
    if !scanner.isScanning { try? scanner.startScanning() }
  }

  static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) {
    scanner.stopScanning()
  }

  final class Coordinator: NSObject, DataScannerViewControllerDelegate {
    var onRead: (String) -> Void

    init(onRead: @escaping (String) -> Void) {
      self.onRead = onRead
    }

    func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
      read(addedItems)
    }

    func dataScanner(_ dataScanner: DataScannerViewController, didUpdate updatedItems: [RecognizedItem], allItems: [RecognizedItem]) {
      read(updatedItems)
    }

    private func read(_ items: [RecognizedItem]) {
      for item in items {
        if case .barcode(let barcode) = item, let text = barcode.payloadStringValue { onRead(text) }
      }
    }
  }
}
