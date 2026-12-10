//
//  SettingsView+GeneralView.swift
//  Meshy
//
//  Created by Ethan Lipnik on 8/6/22.
//

import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension SettingsView {
    struct GeneralView: View {
        @AppStorage("colorSpace")
        var colorSpace: ColorSpace = .sRGB
        @State
        var launchAtLogin: Bool = LaunchAtLogin.isEnabled
        @AppStorage(UpdateChecker.checksAtLaunchKey)
        var checksForUpdatesAtLaunch: Bool = true
        @AppStorage("pauseOnScreenSharing")
        var pauseOnScreenSharing: Bool = true
        @State
        private var customSharingApps: [String] = ScreenSharing.customApps

        var body: some View {
            SectionView {
                Toggle(isOn: $launchAtLogin) {
                    Text("Launch Meshy on system startup")
                }
                .onChange(of: launchAtLogin) { newValue in
                    // Same mechanism as the menu bar toggle, so both always agree.
                    guard newValue != LaunchAtLogin.isEnabled else { return }
                    if newValue {
                        LaunchAtLogin.enable()
                    } else {
                        LaunchAtLogin.disable()
                    }
                }
                .onAppear {
                    launchAtLogin = LaunchAtLogin.isEnabled
                }

                Picker("Color Space", selection: $colorSpace) {
                    ForEach(ColorSpace.allCases, id: \.rawValue) { colorSpace in
                        Text(colorSpace.displayName)
                            .tag(colorSpace)
                    }
                }

                HStack {
                    Toggle("Check for updates at launch", isOn: $checksForUpdatesAtLaunch)
                    Spacer()
                    Button("Check for Updates…") {
                        UpdateChecker.checkNow()
                    }
                }
                Text("Version \(UpdateChecker.currentVersion)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Label {
                    Text("General")
                } icon: {
                    Image(systemName: "gearshape.fill")
                        .foregroundColor(.accentColor)
                }
            }

            SectionView {
                Toggle("Pause when sharing screen", isOn: $pauseOnScreenSharing)

                Text("Automatically pauses for Apple Remote Desktop, Screen Sharing, AirPlay mirroring, and built-in apps (Sill, Discord, Zoom, Teams, Slack, OBS, TeamViewer, AnyDesk, RustDesk, Parsec, FaceTime, Webex, Loom).")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                ForEach(customSharingApps, id: \.self) { identifier in
                    HStack {
                        Text(ScreenSharing.displayName(for: identifier))
                        Spacer()
                        Button {
                            ScreenSharing.removeCustomApp(identifier)
                            customSharingApps = ScreenSharing.customApps
                        } label: {
                            Image(systemName: "minus.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Remove app")
                    }
                }

                HStack {
                    Text("Additional Apps")
                    Spacer()
                    Button("Add App…") {
                        pickCustomSharingApp()
                    }
                }
            } header: {
                Label {
                    Text("Screen Sharing")
                } icon: {
                    Image(systemName: "rectangle.inset.filled.and.person.filled")
                        .foregroundColor(.accentColor)
                }
            }
            .onAppear {
                customSharingApps = ScreenSharing.customApps
            }
        }

        private func pickCustomSharingApp() {
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.application]
            panel.allowsMultipleSelection = true
            panel.canChooseDirectories = false
            panel.directoryURL = URL(fileURLWithPath: "/Applications")
            panel.prompt = "Add"
            if panel.runModal() == .OK {
                for url in panel.urls {
                    ScreenSharing.addCustomApp(at: url)
                }
                customSharingApps = ScreenSharing.customApps
            }
        }
    }
}

struct SettingsView_StartupView_Previews: PreviewProvider {
    static var previews: some View {
        SettingsView.GeneralView()
    }
}
