import SwiftUI

struct LimitProviderToggles: View {
  @ObservedObject var limits: LimitsModel

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 20) {
        ForEach(LimitProvider.allCases) { provider in
          Toggle(
            provider.displayName,
            isOn: Binding(
              get: { limits.enabledProviders.contains(provider) },
              set: { limits.setProvider(provider, enabled: $0) }
            )
          )
          .toggleStyle(.checkbox)
        }
      }
      Text(
        "Runs each tool's own command in the background with your existing login. "
          + "Checking uses none of the limit."
      )
      .font(.caption)
      .foregroundColor(.secondary)
      ForEach(LimitProvider.allCases.filter { limits.errors[$0] != nil }) { provider in
        Text("\(provider.displayName): \(limits.errors[provider] ?? "")")
          .font(.caption)
          .foregroundColor(.red)
      }
    }
  }
}
