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
//      │           │  ▲                       │
//      │           │  │ (3DS challenge        │
//      │           │  │  handled inside       │
//      │           │  │  WebView iframe)      │
//      │           │  ▼                       │
//      │           └──▶  Error Screen  ◀──────┘ (on failure)
//      │                      │
//      └──────────────────────┘ (retry / back)
//
// The flow is driven by a single `CheckoutPhase` enum stored in `@State`.
// This avoids juggling multiple booleans and makes the navigation
// predictable.
//
// ============================================================================

import SwiftUI

// MARK: - Step 1: Define the Payment Result Model
// ────────────────────────────────────────────────
// When the TyroJS checkout completes, the WebView sends a structured
// result back to Swift. We capture the error category, code, and
// message so the native error screen can give actionable guidance.
//
// ## Tyro Error Types (from TyroJS submitPay)
//
// | Type                      | Meaning                                      |
// |---------------------------|----------------------------------------------|
// | CLIENT_VALIDATION_ERROR   | Card fields failed client-side validation     |
// | SERVER_VALIDATION_ERROR   | Tyro server rejected the input                |
// | CARD_ERROR                | Card declined, expired, insufficient funds    |
// | SERVER_ERROR              | Tyro infrastructure or gateway error          |
//
// ## Tyro Pay Request Statuses (from fetchPayRequest)
//
// | Status                    | Meaning                                      |
// |---------------------------|----------------------------------------------|
// | SUCCESS                   | Payment approved                              |
// | FAILED                    | Payment declined or failed                    |
// | VOIDED                    | Payment was voided                            |
// | AWAITING_PAYMENT_INPUT    | Waiting for card details                      |
// | AWAITING_AUTHENTICATION   | 3DS challenge in progress                     |
// | PROCESSING                | Payment is being processed                    |

/// Represents the outcome of a Tyro payment attempt.
/// Passed from `TyroPayWebView` back to `ContentView` via a closure.
enum PaymentResult {
    /// The payment was processed successfully.
    case success

    /// The payment failed.
    /// - `errorType`: The Tyro error category (e.g. "CARD_ERROR").
    /// - `errorCode`: An optional machine-readable code (e.g. "card.declined").
    /// - `message`: A human-readable description.
    case failure(errorType: String, errorCode: String?, message: String)
}

// MARK: - Step 2: Define the Checkout Phase
// ──────────────────────────────────────────
// A single enum drives navigation, preventing impossible states.

/// Describes which screen the user is currently viewing.
enum CheckoutPhase {
    /// The landing page with the "Start Checkout" button.
    case landing
    /// The TyroJS WebView is active (card input + 3DS challenges).
    case checkout(paySecret: String)
    /// A native confirmation screen after a successful payment.
    case confirmation
    /// A native error screen after a failed payment.
    case error(errorType: String, errorCode: String?, message: String)
}

// MARK: - Step 3: Build the Main Content View
// ────────────────────────────────────────────

struct ContentView: View {
    @State private var phase: CheckoutPhase = .landing
    @State private var isLoading = false
    @State private var apiErrorMessage: String?

    var body: some View {
        NavigationStack {
            switch phase {
            case .landing:
                landingView

            case .checkout(let paySecret):
                checkoutView(paySecret: paySecret)

            case .confirmation:
                PaymentConfirmationView {
                    phase = .landing
                }

            case .error(let errorType, let errorCode, let message):
                PaymentErrorView(
                    errorType: errorType,
                    errorCode: errorCode,
                    message: message
                ) {
                    phase = .landing
                }
            }
        }
    }

    // MARK: Landing View

    private var landingView: some View {
        VStack(spacing: 24) {
            Spacer()

            Image(systemName: "creditcard.fill")
                .font(.system(size: 60))
                .foregroundStyle(.indigo)

            Text("Tyro Pay API Demo")
                .font(.title.bold())

            Text("This demo creates a test Pay Request using Tyro's sandbox API, then presents the TyroJS checkout form in a WebView. The form handles card input, 3-D Secure challenges, and Apple Pay. After payment, you'll see a native result screen.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)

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

    private func checkoutView(paySecret: String) -> some View {
        TyroPayWebView(paySecret: paySecret) { result in
            switch result {
            case .success:
                phase = .confirmation
            case .failure(let errorType, let errorCode, let message):
                phase = .error(
                    errorType: errorType,
                    errorCode: errorCode,
                    message: message
                )
            }
        }
        .ignoresSafeArea(.all, edges: .bottom)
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
    // In production, this call goes to YOUR backend (never expose your
    // API key in the app). For this demo we use the public sandbox
    // endpoint which requires no authentication.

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

                let (data, response) = try await URLSession.shared.data(for: request)

                // Validate HTTP status before decoding.
                if let http = response as? HTTPURLResponse,
                   !(200...299).contains(http.statusCode) {
                    let body = String(data: data, encoding: .utf8) ?? ""
                    apiErrorMessage = "Server returned \(http.statusCode). \(body)"
                    isLoading = false
                    return
                }

                let decoded = try JSONDecoder().decode(PayRequestResponse.self, from: data)
                phase = .checkout(paySecret: decoded.paySecret)
            } catch let error as URLError {
                // Provide a user-friendly message for common network errors.
                switch error.code {
                case .notConnectedToInternet:
                    apiErrorMessage = "No internet connection. Please check your network."
                case .timedOut:
                    apiErrorMessage = "The request timed out. Please try again."
                default:
                    apiErrorMessage = "Network error: \(error.localizedDescription)"
                }
            } catch {
                apiErrorMessage = "Failed to create pay request: \(error.localizedDescription)"
            }
            isLoading = false
        }
    }
}

// MARK: - Step 5: Decode the Pay Request Response
// ────────────────────────────────────────────────

private struct PayRequestResponse: Decodable {
    let paySecret: String
}

// MARK: - Step 7: Native Confirmation Screen
// ───────────────────────────────────────────

struct PaymentConfirmationView: View {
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
// The error screen displays categorised information so the user
// understands whether they should retry (e.g. CARD_ERROR with a
// different card) or contact support (e.g. SERVER_ERROR).

struct PaymentErrorView: View {
    let errorType: String
    let errorCode: String?
    let message: String
    var onRetry: () -> Void

    /// Returns a user-friendly title based on the Tyro error category.
    private var title: String {
        switch errorType {
        case "CARD_ERROR":
            return "Card Declined"
        case "CLIENT_VALIDATION_ERROR":
            return "Invalid Details"
        case "SERVER_VALIDATION_ERROR":
            return "Validation Error"
        case "SERVER_ERROR":
            return "Server Error"
        case "NETWORK_ERROR":
            return "Connection Lost"
        case "THREEDS_ERROR":
            return "Authentication Failed"
        default:
            return "Payment Failed"
        }
    }

    /// Returns contextual guidance based on the error category.
    private var guidance: String {
        switch errorType {
        case "CARD_ERROR":
            return "Your card was declined. Please try a different card or contact your bank."
        case "CLIENT_VALIDATION_ERROR":
            return "Please check your card details and try again."
        case "SERVER_VALIDATION_ERROR":
            return "The payment details could not be verified. Please try again."
        case "SERVER_ERROR":
            return "Something went wrong on our end. Please try again later."
        case "NETWORK_ERROR":
            return "The connection was lost during payment. Please check your internet and try again."
        case "THREEDS_ERROR":
            return "3-D Secure authentication was not completed. Please try again or use a different card."
        default:
            return "An unexpected error occurred. Please try again."
        }
    }

    /// Icon for the error type.
    private var iconName: String {
        switch errorType {
        case "CARD_ERROR": return "creditcard.trianglebadge.exclamationmark"
        case "NETWORK_ERROR": return "wifi.slash"
        case "THREEDS_ERROR": return "lock.trianglebadge.exclamationmark"
        default: return "xmark.circle.fill"
        }
    }

    var body: some View {
        VStack(spacing: 16) {
            Spacer()

            Image(systemName: iconName)
                .font(.system(size: 70))
                .foregroundStyle(.red)

            Text(title)
                .font(.title.bold())

            Text(guidance)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)

            // Show the raw error message and code for transparency /
            // debugging. In production you might hide this behind a
            // "Show Details" disclosure.
            VStack(alignment: .leading, spacing: 6) {
                if let errorCode {
                    Label(errorCode, systemImage: "number")
                        .font(.caption.monospaced())
                }
                Label(message, systemImage: "info.circle")
                    .font(.caption)
            }
            .foregroundStyle(.secondary)
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.5))
            .clipShape(RoundedRectangle(cornerRadius: 10))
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
