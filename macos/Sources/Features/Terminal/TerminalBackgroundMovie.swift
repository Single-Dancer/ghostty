import AppKit
import AVFoundation
import SwiftUI

/// One muted playback layer below the split tree. The enclosing view sizes
/// the movie and its poster identically, including when the sidebar moves.
struct TerminalBackgroundMovie: NSViewRepresentable {
    let asset: AVURLAsset

    func makeNSView(context: Context) -> PlaybackView {
        PlaybackView(asset: asset)
    }

    func updateNSView(_ view: PlaybackView, context: Context) {}

    final class PlaybackView: NSView {
        private let player = AVQueuePlayer()
        private let looper: AVPlayerLooper

        init(asset: AVURLAsset) {
            player.isMuted = true
            looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(asset: asset))
            super.init(frame: .zero)
            let playback = AVPlayerLayer(player: player)
            playback.videoGravity = .resize
            layer = playback
            wantsLayer = true
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let notification = NSWindow.didChangeOcclusionStateNotification
            let center = NotificationCenter.default
            center.removeObserver(self, name: notification, object: nil)
            if let window {
                center.addObserver(self, selector: #selector(syncPlayback), name: notification, object: window)
            }
            syncPlayback()
        }

        override func viewDidHide() {
            super.viewDidHide()
            player.pause()
        }

        override func viewDidUnhide() {
            super.viewDidUnhide()
            syncPlayback()
        }

        @objc private func syncPlayback() {
            if window?.occlusionState.contains(.visible) == true && !isHiddenOrHasHiddenAncestor {
                player.play()
            } else {
                player.pause()
            }
        }
    }
}
