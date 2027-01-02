import SwiftUI

struct SettingsView: View {
  @EnvironmentObject private var model: AppModel

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 0) {
        dataSourcesSection
        sectionDivider
        settingsSection("Subscription Limits") {
          LimitProviderToggles(limits: model.limits)
        }
        sectionDivider
        startupSection
        sectionDivider
        dependenciesSection
        sectionDivider
        refreshSection
        sectionDivider
        maintenanceSection
        sectionDivider
        aboutSection
      }
      .padding(.horizontal, 28)
      .padding(.vertical, 22)
    }
    .frame(width: 620, height: 620)
    .background(Color(nsColor: .windowBackgroundColor))
  }

  private var dataSourcesSection: some View {
    settingsSection("Data Sources") {
      VStack(alignment: .leading, spacing: 10) {
        Toggle(
          "Include automated sessions",
          isOn: Binding(
            get: { model.effectiveIncludeAutomated },
            set: { model.includeAutomatedSessions = $0 })
        )
        .toggleStyle(.checkbox)
        .disabled(
          model.agentsviewServerURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        if model.agentsviewServerURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
          helperText(
            "The local CLI always includes automated sessions. Connect to an AgentsView server to filter them."
          )
        }

        helperText(
          "Agents with priced usage in the \(discoveryPeriod) are discovered through agentsview. "
            + "Turning one off hides it without stopping imports or deleting history."
        )

        if model.discoveredAgents.isEmpty {
          if model.isRefreshing && !model.hasDiscoveryCache {
            HStack(spacing: 8) {
              ProgressView()
                .controlSize(.small)
              helperText("Discovering local agents…")
            }
          } else if let error = model.statusMessage {
            helperText("Could not look for agents. \(error)")
              .lineLimit(4)
          } else {
            helperText("No agents with priced usage were found in the \(discoveryPeriod).")
          }
        } else {
          LazyVGrid(
            columns: [
              GridItem(.flexible(minimum: 150), alignment: .leading),
              GridItem(.flexible(minimum: 150), alignment: .leading),
            ],
            alignment: .leading,
            spacing: 8
          ) {
            ForEach(model.discoveredAgents) { agent in
              sourceToggle(agent)
            }
          }
        }
      }
    }
  }

  private var discoveryPeriod: String {
    model.chartMode == .oneYear ? "past 12 months" : "past 30 days"
  }

  private var startupSection: some View {
    settingsSection("Startup") {
      settingsRow("Launch") {
        VStack(alignment: .leading, spacing: 4) {
          Toggle("Start at login", isOn: $model.startAtLogin)
            .toggleStyle(.checkbox)

          if let message = model.loginItemMessage {
            helperText(message)
          }
        }
      }
    }
  }

  private var dependenciesSection: some View {
    settingsSection("Dependencies") {
      settingsRow("agentsview server", alignment: .top) {
        VStack(alignment: .leading, spacing: 6) {
          HStack(spacing: 8) {
            TextField(
              "Leave blank to use the local CLI",
              text: $model.agentsviewServerURL
            )
            .textFieldStyle(.roundedBorder)

            Button("Clear") {
              model.agentsviewServerURL = ""
            }
            .disabled(model.agentsviewServerURL.isEmpty)
          }

          helperText("Example: http://127.0.0.1:18080")
        }
      }

      if !model.agentsviewServerURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        settingsRow("Server token", alignment: .top) {
          VStack(alignment: .leading, spacing: 6) {
            SecureField(
              "Optional",
              text: Binding(
                get: { model.agentsviewServerToken },
                set: { model.setServerToken($0) })
            )
            .textFieldStyle(.roundedBorder)
            .accessibilityLabel("Server token")
            helperText("Saved in your login keychain for this server.")
            if let error = model.serverTokenError {
              Text(error).font(.caption).foregroundStyle(.red)
            }
          }
        }
      }

      settingsRow("agentsview path", alignment: .top) {
        VStack(alignment: .leading, spacing: 6) {
          HStack(spacing: 8) {
            TextField(
              "Leave blank to auto-detect",
              text: $model.agentsviewPath
            )
            .textFieldStyle(.roundedBorder)

            Button("Clear") {
              model.agentsviewPath = ""
            }
            .disabled(model.agentsviewPath.isEmpty)
          }

          helperText("Executable file path. Leave blank to auto-detect, including mise.")
        }
      }
    }
  }

  private var refreshSection: some View {
    settingsSection("Refresh") {
      settingsRow("Update Frequency") {
        HStack(spacing: 14) {
          Picker("Update Frequency", selection: $model.refreshInterval) {
            ForEach(RefreshInterval.allCases) { interval in
              Text(interval.title).tag(interval)
            }
          }
          .labelsHidden()
          .frame(width: 210, alignment: .leading)

          Button("Refresh Now") {
            model.refreshNow()
          }
          .disabled(model.isRefreshing)
        }
      }
    }
  }

  private var maintenanceSection: some View {
    settingsSection("Maintenance") {
      settingsRow("Data Maintenance", alignment: .top) {
        VStack(alignment: .leading, spacing: 8) {
          Picker("Data Maintenance", selection: $model.maintenanceMode) {
            ForEach(MaintenanceMode.allCases) { mode in
              Text(mode.title).tag(mode)
            }
          }
          .labelsHidden()
          .pickerStyle(.segmented)
          .frame(width: 280, alignment: .leading)

          helperText(model.maintenanceMode.detail)

          HStack(spacing: 12) {
            Button("Run Maintenance Now") {
              model.runMaintenance(force: true)
            }
            .disabled(model.isMaintaining)

            if let lastRun = model.lastMaintenanceAt {
              helperText("Last run \(lastRunText(lastRun))")
            }
          }

          if let message = model.maintenanceMessage {
            helperText(message)
          }
        }
      }
    }
  }

  private func lastRunText(_ date: Date) -> String {
    let isToday = Calendar.current.isDateInToday(date)
    return date.formatted(date: isToday ? .omitted : .abbreviated, time: .shortened)
  }

  private var aboutSection: some View {
    settingsSection("About") {
      settingsRow("") {
        VStack(alignment: .leading, spacing: 5) {
          Text(AppInfo.displayName)
            .font(.headline)

          HStack(spacing: 14) {
            helperText("Version \(AppInfo.version)")
            helperText("Git \(AppInfo.gitHash)")
          }

          helperText("Built \(AppInfo.buildDate)")
          helperText("Copyright (c) \(AppInfo.currentYear) Wes McKinney")
        }
      }
    }
  }

  private var sectionDivider: some View {
    Divider()
      .padding(.vertical, 14)
  }

  private func settingsSection<Content: View>(
    _ title: String,
    @ViewBuilder content: () -> Content
  ) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      Text(title)
        .font(.headline)
      content()
    }
  }

  private func settingsRow<Content: View>(
    _ title: String,
    alignment: VerticalAlignment = .center,
    @ViewBuilder content: () -> Content
  ) -> some View {
    HStack(alignment: alignment, spacing: 16) {
      Text(title)
        .font(.callout)
        .foregroundColor(.secondary)
        .frame(width: 130, alignment: .trailing)

      content()
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func sourceToggle(_ agent: UsageAgent) -> some View {
    Toggle(
      agent.displayName,
      isOn: Binding(
        get: { model.isAgentEnabled(agent) },
        set: { model.setAgent(agent, enabled: $0) }
      )
    )
    .toggleStyle(.checkbox)
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func helperText(_ text: String) -> some View {
    Text(text)
      .font(.caption)
      .foregroundColor(.secondary)
  }
}
