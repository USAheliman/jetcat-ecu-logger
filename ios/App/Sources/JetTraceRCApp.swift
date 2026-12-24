// JetTrace RC iPhone app :: JetTraceRCApp.swift
//
// Home screen (loggers found nearby, the flights on this phone) -> the logger's own pages
// (WebScreen). Same layout as the Android app's home screen.
// GPL-3.0-or-later.

import SwiftUI

@main
struct JetTraceRCApp: App {
    @StateObject private var model = AppModel.shared
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            RootView(model: model, ble: model.ble)
                .onChange(of: phase) { p in
                    if p == .background { model.store.flush() }
                }
        }
    }
}

struct RootView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var ble: LoggerBle

    var body: some View {
        ZStack(alignment: .bottom) {
            if model.showingWeb {
                WebScreen(model: model).id(model.demo)   // a fresh page when switching demo <-> flights
            } else {
                HomeView(model: model, ble: ble)
            }
            if let t = model.toastText {
                Text(t)
                    .font(.subheadline)
                    .foregroundColor(.white)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(Color.black.opacity(0.82))
                    .cornerRadius(10)
                    .padding(.bottom, 28).padding(.horizontal, 20)
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: model.toastText)
        .onReceive(ble.$state) { s in model.bleStateChanged(s) }
    }
}

struct HomeView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var ble: LoggerBle

    private var statusText: String {
        switch ble.state {
        case .idle, .scanning: return "Looking for loggers… press the logger's button or plug it into an ECU to wake it."
        case .connecting(let n): return "Connecting to \(n)…"
        case .reconnecting(let n): return "Reconnecting to \(n)…"
        case .ready(let n): return "Connected to \(n)"
        case .failed(let m): return m
        }
    }

    /// One logger in the list. Owners (firmware 1.4+): this phone's own loggers come first;
    /// someone else's are greyed and ask before connecting (look only).
    @ViewBuilder private func loggerRow(_ d: LoggerBle.Discovered) -> some View {
        let note: String = d.flags < 0 ? ""
            : d.mine ? (d.ecuOn ? "Yours · plugged in" : "Yours")
            : d.claimed ? "Someone else's · look only"
            : "New · no owner yet" + (d.ecuOn ? " · plugged in" : "")
        Button { model.tapLogger(d) } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(d.name).font(.body.weight(.medium))
                    if !note.isEmpty { Text(note).font(.caption).foregroundColor(.secondary) }
                }
                Spacer()
                Text("\(LoggerBle.signalWord(d.rssi)) (\(d.rssi) dBm)")
                    .font(.footnote)
                    .foregroundColor(LoggerBle.tooWeak(d.rssi) ? .orange : .secondary)
            }
            .padding(.vertical, 4)
            .opacity(d.claimed && !d.mine ? 0.5 : 1)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("JetTrace RC").font(.largeTitle.bold())
            Text(statusText).font(.subheadline).foregroundColor(.secondary)
            if let note = ble.connectNote { Text(note).font(.footnote).foregroundColor(.orange) }
            List {
                let mine = ble.found.filter { $0.mine }, rest = ble.found.filter { !$0.mine }
                if !mine.isEmpty {
                    Section(header: Text("Your loggers")) { ForEach(mine) { loggerRow($0) } }
                }
                if !rest.isEmpty {
                    Section(header: Text(mine.isEmpty ? "Loggers nearby" : "Other loggers nearby")) { ForEach(rest) { loggerRow($0) } }
                }
            }
            .listStyle(.plain)
            .overlay {
                if ble.found.isEmpty {
                    VStack(spacing: 8) {
                        ProgressView()
                        Text("Searching…").font(.footnote).foregroundColor(.secondary)
                    }
                }
            }
            Button { model.showWeb() } label: {
                Text("View flights on this phone (\(model.store.count()))")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            Button { model.showDemo() } label: {
                Text("Try the demo: real flights, no logger needed")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
            }
            .buttonStyle(.bordered)
            if AppModel.isAppStore {
                Text("App version \(model.appVersion)")
                    .font(.caption).foregroundColor(.secondary)
                    .padding(.top, 4)
            } else {
                Button { model.updates.checkApp(manual: true) } label: {
                    Text("App version \(model.appVersion) · tap to check for updates")
                        .font(.caption).foregroundColor(.secondary)
                }
                .padding(.top, 4)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 16)
        .padding(.bottom, 12)
        .onAppear { ble.startScan() }
        .onDisappear { ble.stopScan() }
    }
}
