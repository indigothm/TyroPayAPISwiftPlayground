// ============================================================================
// MARK: - ContentView.swift
// ============================================================================
//
// This file contains the main checkout flow coordinator and the native
// result screens (confirmation and error).
//
// ## Flow
//
//   Landing  ──▶  WebView Checkout  ──▶  Confirmation (success)
//      │                │                       │
//      │                └──▶  Error Screen  ◀───┘ (on failure)
//      │                          │
//      └──────────────────────────┘ (retry / back)
//
// The flow is driven by a single `CheckoutPhase` enum stored in `@State`.
// This avoids juggling multiple booleans and makes the navigation
// predictable.
//
// ============================================================================

import SwiftUI

// MARK: - Step 1: Define the Payment Result Model
// ────────────────────────────────────────────────
// When the TyroJS checkout completes, the WebView sends a result back to
// Swift. We model the two possible outcomes — success or failure — with a
// simple enum so the rest of the UI can react to it in a type-safe way.

/// Represents the outcome of a Tyro payment attempt.
/// Passed from `TyroPayWebView` back to `ContentView` via a closure.
enum PaymentResult {
    /// The payment was processed successfully.
    case success
    /// The payment failed. `message` contains a human-readable reason.
    case failure(message: String)
}

// MARK: - Step 2: Define the Checkout Phase
// ──────────────────────────────────────────
// Instead of multiple `@State` booleans (`showCheckout`, `showError`, …),
// a single enum keeps the screen state clear and prevents impossible
// combinations like "showing both checkout and confirmation at once".

/// Describes which screen the user is currently viewing.
enum CheckoutPhase {
    /// The landing page with the "Start Checkout" button.
    case landing
    /// The TyroJS WebView is active and the user is entering card details.
    case checkout(paySecret: String)
    /// A native confirmation screen after a successful payment.
    case confirmation
    /// A native error screen after a failed payment.
    case error(message: String)
}

// MARK: - Step 3: Build the Main Content View
// ────────────────────────────────────────────
// `ContentView` is the root of the app. It observes `phase` and renders
// the appropriate child view.

struct ContentView: View {
    /// The current phase of the checkout flow.
    @State private var phase: CheckoutPhase = .landing

    /// Whether a network request to create the Pay Request is in progress.
    @State private var isLoading = false

    /// An inline error shown on the landing page if the Pay Request
    /// creation fails (e.g. network error).
    @State private var apiErrorMessage: String?

    var body: some View {
        NavigationStack {
            // Switch on the current phase to decide which screen to show.
            switch phase {
            case .landing:
                landingView

            case .checkout(let paySecret):
                checkoutView(paySecret: paySecret)

            case .confirmation:
                PaymentConfirmationView {
                    // When the user taps "Done", return to the landing page
                    // so they can start another payment.
                    phase = .landing
                }

            case .error(let message):
                PaymentErrorView(message: message) {
                    // "Try Again" returns to the landing page so the user
                    // can create a fresh Pay Request and retry.
                    phase = .landing
                }
            }
        }
    }

    // MARK: Landing View

    /// The initial screen the user sees. It explains the demo and provides
    /// a button to kick off the checkout flow.
    private var landingView: some View {
        VStack(spacing: 24) {
            Spacer()

            Image(systemName: "creditcard.fill")
                .font(.system(size: 60))
                .foregroundStyle(.indigo)

            Text("Tyro Pay API Demo")
                .font(.title.bold())

            Text("This demo creates a test Pay Request using Tyro's sandbox API, then presents the TyroJS checkout form in a WebView. After payment, you'll see a native confirmation or error screen.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)

            // Show an error if the Pay Request creation failed.
            if let apiErrorMessage {
                Label(apiErrorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 32)
            }

            Button {
                startCheckout()
            } label: {
                HStack {
                    if isLoading {
                        ProgressView()
                            .tint(.white)
                    }
                    Text(isLoading ? "Creating Pay Request..." : "Start Checkout")
                }
                .frame(maxWidth: .infinity)
                .padding()
                .background(.indigo)
                .foregroundStyle(.white)
                .clipShape(RoundedRectangle(cornerRadius: 12))
            }
            .disabled(isLoading)
            .padding(.horizontal, 32)

            Spacer()
        }
        .navigationTitle("Tyro Pay Demo")
    }

    // MARK: Checkout View

    /// Wraps the `TyroPayWebView` and provides a Cancel button.
    /// When the WebView reports a result, we transition to the
    /// appropriate native screen.
    private func checkoutView(paySecret: String) -> some View {
        TyroPayWebView(paySecret: paySecret) { result in
            // Step 6 (below): This closure fires when JavaScript posts a
            // payment result. We transition to the native screen.
            switch result {
            case .success:
                phase = .confirmation
            case .failure(let message):
                phase = .error(message: message)
            }
        }
        .navigationTitle("Checkout")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") {
                    phase = .landing
                }
            }
        }
    }

    // MARK: - Step 4: Create the Pay Request via Tyro's API
    // ─────────────────────────────────────────────────────
    // In a production app, this call would go to YOUR backend, which then
    // creates the Pay Request server-to-server (using your Tyro API key)
    // and returns the `paySecret` to the client.
    //
    // For this demo we call Tyro's public demo endpoint directly, which
    // generates a sandbox `paySecret` without authentication.

    /// Calls `POST https://api.tyro.com/connect/pay/demo/requests` to
    /// create a test Pay Request and obtain a `paySecret`.
    private func startCheckout() {
        isLoading = true
        apiErrorMessage = nil

        Task {
            do {
                let url = URL(string: "https://api.tyro.com/connect/pay/demo/requests")!
                var request = URLRequest(url: url)
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try JSONEncoder().encode(["test": true])

                let (data, _) = try await URLSession.shared.data(for: request)
                let response = try JSONDecoder().decode(PayRequestResponse.self, from: data)

                // Transition to the checkout phase with the received secret.
                phase = .checkout(paySecret: response.paySecret)
            } catch {
                apiErrorMessage = "Failed to create pay request: \(error.localizedDescription)"
            }
            isLoading = false
        }
    }
}

// MARK: - Step 5: Decode the Pay Request Response
// ────────────────────────────────────────────────
// The demo endpoint returns JSON like `{ "paySecret": "..." }`.
// We only need the `paySecret` field.

/// A minimal Decodable for the Tyro demo Pay Request response.
private struct PayRequestResponse: Decodable {
    let paySecret: String
}

// MARK: - Step 7: Native Confirmation Screen
// ───────────────────────────────────────────
// After a successful payment, the WebView posts `{ status: "SUCCESS" }`
// to Swift. We dismiss the WebView and show this native SwiftUI screen
// so the user gets a polished, accessible confirmation experience.

/// A full-screen confirmation shown when the payment succeeds.
struct PaymentConfirmationView: View {
    /// Called when the user taps "Done" to return to the landing page.
    var onDone: () -> Void

    var body: some View {
        VStack(spacing: 20) {
            Spacer()

            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 80))
                .foregroundStyle(.green)

            Text("Payment Successful")
                .font(.title.bold())

            Text("Thank you for your purchase! Your order has been confirmed and is being processed.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)

            Spacer()

            Button {
                onDone()
            } label: {
                Text("Done")
                    .frame(maxWidth: .infinity)
                    .padding()
                    .background(.green)
                    .foregroundStyle(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
            }
            .padding(.horizontal, 32)
            .padding(.bottom, 40)
        }
        .navigationTitle("Confirmed")
        .navigationBarBackButtonHidden(true)
    }
}

// MARK: - Step 8: Native Error Screen
// ────────────────────────────────────
// If the payment fails — whether due to a declined card, a network
// timeout, or a Tyro-side error — the WebView posts the error message
// to Swift. We show this native screen so the user can read the error
// and choose to retry.

/// A full-screen error view shown when the payment fails.
struct PaymentErrorView: View {
    /// A human-readable description of what went wrong.
    let message: String

    /// Called when the user taps "Try Again" to return to the landing page.
    var onRetry: () -> Void

    var body: some View {
        VStack(spacing: 20) {
            Spacer()

            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 80))
                .foregroundStyle(.red)

            Text("Payment Failed")
                .font(.title.bold())

            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)

            Spacer()

            Button {
                onRetry()
            } label: {
                Text("Try Again")
                    .frame(maxWidth: .infinity)
                    .padding()
                    .background(.indigo)
                    .foregroundStyle(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
            }
            .padding(.horizontal, 32)
            .padding(.bottom, 40)
        }
        .navigationTitle("Error")
        .navigationBarBackButtonHidden(true)
    }
}
