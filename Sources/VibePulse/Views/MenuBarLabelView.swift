import SwiftUI

struct MenuBarLabelView: View {
  let totalText: String
  var updatePending = false
  var refreshFailed = false

  var body: some View {
    HStack(spacing: 6) {
      if refreshFailed {
        Image(systemName: "exclamationmark.triangle.fill")
          .accessibilityLabel("Not up to date")
      } else {
        Image(systemName: updatePending ? "arrow.down.circle.fill" : "waveform.path.ecg")
          .symbolRenderingMode(.hierarchical)
      }
      Text(totalText)
        .font(.system(size: 12, weight: .semibold, design: .rounded))
        .monospacedDigit()
    }
  }
}
