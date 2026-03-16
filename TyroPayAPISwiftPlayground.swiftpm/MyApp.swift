// ============================================================================
// MARK: - Tyro Pay API Integration Tutorial
// ============================================================================
//
// This Swift Playground app demonstrates how to integrate the Tyro Pay API
// (https://docs.connect.tyro.com/app/apis/pay/0.9) into a SwiftUI app
// using a WKWebView to host the TyroJS checkout form.
//
// ## Architecture Overview
//
// The app follows a simple three-screen flow:
//
//   1. **ContentView** — Landing page with a "Start Checkout" button. When
//      tapped, it calls Tyro's demo API to create a Pay Request and obtain
//      a `paySecret`.
//
//   2. **TyroPayWebView** — A `UIViewRepresentable` wrapping `WKWebView`.
//      It loads a self-contained HTML page that embeds the TyroJS SDK,
//      renders the card input form (with Apple Pay / Google Pay options),
//      and handles payment submission. Results are sent back to Swift via
//      `WKScriptMessageHandler`.
//
//   3. **PaymentConfirmationView / PaymentErrorView** — Native SwiftUI
//      screens shown after the payment completes. On success the user sees
//      a confirmation; on failure they see the error and can retry.
//
// ## Key Concepts
//
// - **Pay Secret**: A one-time token returned by Tyro when you create a
//   Pay Request. It authorises the TyroJS SDK to render the payment form
//   for that specific transaction.
//
// - **TyroJS SDK**: A JavaScript library loaded from Tyro's CDN that
//   handles PCI-compliant card input, tokenisation, 3-D Secure, and
//   wallet payments. We embed it inside a `WKWebView`.
//
// - **WKScriptMessageHandler**: The bridge between JavaScript and Swift.
//   When the payment completes (or fails), the JS posts a message to
//   `window.webkit.messageHandlers.paymentResult` which the Coordinator
//   receives and forwards to SwiftUI via a callback closure.
//
// ## Files
//
// | File                    | Purpose                                       |
// |-------------------------|-----------------------------------------------|
// | `MyApp.swift`           | App entry point and architecture overview      |
// | `ContentView.swift`     | Checkout flow coordinator + result screens     |
// | `TyroPayWebView.swift`  | WKWebView wrapper hosting the TyroJS form      |
//
// ============================================================================

import SwiftUI

@main
struct MyApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
