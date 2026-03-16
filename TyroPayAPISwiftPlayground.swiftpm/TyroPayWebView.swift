// ============================================================================
// MARK: - TyroPayWebView.swift
// ============================================================================
//
// This file contains the `UIViewRepresentable` that wraps a `WKWebView`
// and loads a self-contained HTML page embedding the TyroJS SDK.
//
// ## Why WKWebView instead of the new SwiftUI WebView?
//
// The new `WebView` (WebKit for SwiftUI, introduced at WWDC 2025) only
// supports loading content via a `URL` or a `WebPage` object. It does
// not expose a `loadHTMLString(_:baseURL:)` equivalent, which we need
// to inject our custom checkout HTML with the TyroJS `<script>` tag.
// Therefore, we use `WKWebView` wrapped in `UIViewRepresentable`.
//
// ## How JS → Swift communication works
//
// 1. We register a `WKScriptMessageHandler` named `"paymentResult"` on
//    the web view's `userContentController`.
//
// 2. Inside the HTML, JavaScript calls:
//      window.webkit.messageHandlers.paymentResult.postMessage({ ... })
//
// 3. The Coordinator's `userContentController(_:didReceive:)` method
//    receives the dictionary, parses the `status` field, and calls the
//    `onResult` closure — which ultimately drives the native SwiftUI
//    navigation back in `ContentView`.
//
// ============================================================================

import SwiftUI
import WebKit

// MARK: - Step 6: The WebView Bridge
// ───────────────────────────────────
// `TyroPayWebView` is the heart of the integration. It creates a
// `WKWebView`, loads the checkout HTML, and forwards payment results
// to SwiftUI through the `onResult` closure.

/// A SwiftUI view that embeds a `WKWebView` hosting the TyroJS checkout form.
///
/// Usage:
/// ```swift
/// TyroPayWebView(paySecret: "paysec_...") { result in
///     switch result {
///     case .success:
///         // Navigate to confirmation screen
///     case .failure(let message):
///         // Navigate to error screen
///     }
/// }
/// ```
struct TyroPayWebView: UIViewRepresentable {

    /// The pay secret obtained from the Tyro Pay Request API.
    /// This token authorises TyroJS to render the payment form for
    /// this specific transaction.
    let paySecret: String

    /// A closure called when the payment completes (success or failure).
    /// This bridges the JavaScript result back into the SwiftUI world.
    let onResult: (PaymentResult) -> Void

    // MARK: UIViewRepresentable

    func makeCoordinator() -> Coordinator {
        Coordinator(onResult: onResult)
    }

    func makeUIView(context: Context) -> WKWebView {
        // --- Configure the WKWebView ---
        let configuration = WKWebViewConfiguration()

        // Allow inline media playback (some payment UIs, e.g. 3DS
        // challenge frames, may embed media).
        configuration.allowsInlineMediaPlayback = true

        // Register the JS → Swift message handler.
        // Any call to `window.webkit.messageHandlers.paymentResult.postMessage(...)`
        // in the HTML will be routed to the Coordinator.
        configuration.userContentController.add(
            context.coordinator,
            name: "paymentResult"
        )

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator

        // Enable Safari Web Inspector in debug builds so you can
        // connect Safari → Develop → <Simulator> and inspect the page.
        #if DEBUG
        if #available(iOS 16.4, *) {
            webView.isInspectable = true
        }
        #endif

        // --- Load the checkout HTML ---
        // We use `loadHTMLString(_:baseURL:)` with the Tyro CDN origin
        // as the base URL. This allows the `<script src="...tyro.js">`
        // tag in the HTML to resolve correctly.
        let html = Self.checkoutHTML(paySecret: paySecret)
        webView.loadHTMLString(
            html,
            baseURL: URL(string: "https://pay.connect.tyro.com")
        )
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        // The page is loaded once in `makeUIView`; no updates needed.
    }

    // MARK: - Coordinator
    // ────────────────────
    // The Coordinator acts as:
    // • `WKScriptMessageHandler` — receives messages from JavaScript.
    // • `WKNavigationDelegate`   — allows all navigations so the SDK
    //   resources (scripts, iframes for 3DS, etc.) can load freely.

    class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {

        /// The closure to call when a payment result arrives from JS.
        private let onResult: (PaymentResult) -> Void

        /// Tracks whether we've already delivered a result, to avoid
        /// calling `onResult` multiple times for the same payment.
        private var hasDeliveredResult = false

        init(onResult: @escaping (PaymentResult) -> Void) {
            self.onResult = onResult
        }

        // MARK: WKScriptMessageHandler

        /// Called when JavaScript posts a message to the
        /// `"paymentResult"` handler.
        ///
        /// Expected message format:
        /// ```json
        /// { "status": "SUCCESS" }
        /// // or
        /// { "status": "ERROR", "error": "Declined by issuer" }
        /// ```
        func userContentController(
            _ userContentController: WKUserContentController,
            didReceive message: WKScriptMessage
        ) {
            guard !hasDeliveredResult else { return }

            guard let body = message.body as? [String: Any],
                  let status = body["status"] as? String else {
                return
            }

            hasDeliveredResult = true

            if status == "SUCCESS" {
                onResult(.success)
            } else {
                let errorMessage = body["error"] as? String
                    ?? "Payment was not successful (status: \(status))."
                onResult(.failure(message: errorMessage))
            }
        }

        // MARK: WKNavigationDelegate

        /// Allow all navigations so the Tyro SDK resources (scripts,
        /// iframes for 3-D Secure challenges, etc.) can load.
        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
        ) {
            decisionHandler(.allow)
        }
    }

    // MARK: - Checkout HTML
    // ─────────────────────
    // The HTML below is a self-contained checkout page that:
    //
    //  1. Loads TyroJS from Tyro's CDN.
    //  2. Initialises the SDK with the `paySecret`.
    //  3. Renders a styled card-input form (plus Apple Pay / Google Pay).
    //  4. On submission, calls `tyro.submitPay()` and then
    //     `tyro.fetchPayRequest()` to check the result.
    //  5. Posts the result back to Swift via the message handler.
    //
    // The HTML does NOT render its own success/error UI. Instead it
    // immediately notifies Swift so the app can show a native screen.

    /// Builds the checkout HTML string with the given `paySecret`
    /// interpolated into the JavaScript initialisation code.
    static func checkoutHTML(paySecret: String) -> String {
        """
        <!DOCTYPE html>
        <html lang="en">
        <head>
            <meta charset="UTF-8" />
            <meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=1.0, user-scalable=no">
            <title>Tyro Pay Checkout</title>

            <!-- Step A: Load the TyroJS SDK from Tyro's CDN.
                 This script provides the global `Tyro()` constructor. -->
            <script src="https://pay.connect.tyro.com/v1/tyro.js" crossorigin="anonymous"></script>

            <style>
                /* ---------- Base Styles ---------- */
                * {
                    box-sizing: border-box;
                    font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI',
                                 Roboto, Helvetica, Arial, sans-serif;
                }
                body {
                    margin: 0;
                    padding: 16px;
                    background-color: #f9f9f9;
                }
                h2 {
                    font-size: 18px;
                    margin: 0 0 12px;
                    color: #222;
                }

                /* ---------- Inline Error Banner ---------- */
                #error-message {
                    border: 1px solid #fab4b4;
                    background-color: #fdeded;
                    border-radius: 8px;
                    color: #5f2120;
                    padding: 10px;
                    margin-bottom: 12px;
                    display: none;
                }

                /* ---------- Order Summary ---------- */
                .order-summary {
                    background: #fff;
                    border: 1px solid #e0e0e0;
                    border-radius: 10px;
                    padding: 16px;
                    margin-bottom: 20px;
                    display: flex;
                    align-items: center;
                }
                .item-image {
                    width: 60px; height: 60px;
                    background-color: #eee;
                    border-radius: 8px;
                    margin-right: 12px;
                    background-image: url('data:image/svg+xml,<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 60 60"><rect fill="%23ddd" width="60" height="60" rx="8"/><text x="50%25" y="54%25" text-anchor="middle" fill="%23999" font-size="10">Item</text></svg>');
                    background-size: cover;
                }
                .item-details { flex: 1; }
                .item-title  { font-weight: 600; font-size: 15px; }
                .item-meta   { color: #777; font-size: 13px; margin-top: 4px; }
                .item-price  { font-weight: 700; font-size: 16px; }

                /* ---------- Pay Form ---------- */
                #tyro-pay-form { min-width: 200px; }

                #pay-form-submit {
                    width: 100%;
                    margin-top: 16px;
                    padding: 14px;
                    border: none;
                    border-radius: 8px;
                    background-color: #453de1;
                    color: #fff;
                    font-size: 16px;
                    font-weight: 600;
                    cursor: pointer;
                }
                #pay-form-submit:hover    { background-color: #5949e5; }
                #pay-form-submit:disabled { opacity: 0.6; cursor: not-allowed; }

                /* ---------- Loading States ---------- */
                .loading-container {
                    display: flex;
                    justify-content: center;
                    align-items: center;
                    min-height: 100px;
                }
                .spinner {
                    width: 32px; height: 32px;
                    border: 3px solid #e0e0e0;
                    border-top-color: #453de1;
                    border-radius: 50%;
                    animation: spin 0.8s linear infinite;
                }
                @keyframes spin { to { transform: rotate(360deg); } }

                #pay-form { display: none; }

                #submitting-overlay {
                    position: fixed; inset: 0;
                    background: rgba(255,255,255,0.6);
                    display: none;
                    justify-content: center;
                    align-items: center;
                    z-index: 100;
                }
            </style>
        </head>
        <body>
            <!-- Inline error banner (shown/hidden by JS) -->
            <div id="error-message"></div>

            <!-- Initial loading spinner while TyroJS initialises -->
            <div id="loading-state" class="loading-container">
                <div class="spinner"></div>
            </div>

            <!-- Overlay spinner shown while a payment is being processed -->
            <div id="submitting-overlay">
                <div class="spinner"></div>
            </div>

            <!-- The checkout form (hidden until TyroJS is ready) -->
            <form id="pay-form">
                <h2>Order Summary</h2>
                <div class="order-summary">
                    <div class="item-image"></div>
                    <div class="item-details">
                        <div class="item-title">Designer Tee</div>
                        <div class="item-meta">Black &middot; Small</div>
                    </div>
                    <div class="item-price">$21.00</div>
                </div>

                <h2>Payment</h2>
                <!-- TyroJS injects secure card input iframes here -->
                <div id="tyro-pay-form"></div>

                <button type="button" id="pay-form-submit">Submit Payment</button>
            </form>

            <script>
                // ─── Step B: Initialise TyroJS ───
                // `liveMode: false` puts the SDK in sandbox/test mode.
                // In production, set this to `true` and use real API keys.
                const tyro = Tyro({ liveMode: false });
                initCheckout();

                async function initCheckout() {
                    // The paySecret is interpolated from Swift at build time.
                    const paySecret = "\(paySecret)";

                    // ─── Step C: Initialise the pay secret ───
                    // This tells TyroJS which Pay Request to render.
                    try {
                        await tyro.init(paySecret);
                    } catch (error) {
                        notifySwiftError(error);
                        return;
                    }

                    // ─── Step D: Create and configure the pay form ───
                    try {
                        const payForm = tyro.createPayForm({
                            theme: 'default',
                            styleProps: {
                                bodyPadding: 0,
                                bodyMinWidth: '200px',
                                bodyMaxWidth: '100%',
                                labelPosition: 'block',
                                inputSpacing: '0',
                                inputPadding: '10',
                                labelPadding: '6 0',
                                labelFontColor: '#222',
                                showSupportedCards: true,
                            },
                            options: {
                                applePay:  { enabled: true },
                                googlePay: { enabled: true },
                            },
                        });

                        // ─── Step E: Wallet payment listeners ───
                        // These fire for Apple Pay / Google Pay flows.
                        payForm.setWalletPaymentBeginListener(function(paymentType) {
                            setSubmittingOverlay(true);
                        });
                        payForm.setWalletPaymentCancelledListener(function(paymentType) {
                            setSubmittingOverlay(false);
                        });
                        payForm.setWalletPaymentCompleteListener(function(paymentType, error) {
                            if (error) {
                                notifySwiftError(error);
                            } else {
                                checkPaymentResult();
                            }
                        });

                        // Called once TyroJS has finished rendering the form fields.
                        payForm.setReadyListener(function() {
                            // Form is ready — no extra action needed.
                        });

                        // ─── Step F: Inject the form into the DOM ───
                        payForm.inject('#tyro-pay-form');
                    } catch (error) {
                        notifySwiftError(error);
                        return;
                    }

                    // ─── Step G: Handle the Submit button ───
                    var payBtn = document.getElementById('pay-form-submit');
                    payBtn.addEventListener('click', async function(e) {
                        e.preventDefault();
                        hideError();
                        setSubmitLoading(true);
                        try {
                            await tyro.submitPay();
                            checkPaymentResult();
                        } catch (error) {
                            setSubmitLoading(false);
                            if (error && error.type === 'CLIENT_VALIDATION_ERROR' && !error.errorCode) {
                                // Inline validation errors are shown by TyroJS
                                // directly in the form — no need to notify Swift.
                            } else {
                                notifySwiftError(error);
                            }
                        }
                    });

                    // Remove the initial spinner and reveal the form.
                    document.getElementById('loading-state').style.display = 'none';
                    document.getElementById('pay-form').style.display = 'block';
                }

                // ─── Step H: Check the final payment status ───
                // After submitPay() or a wallet payment completes, we ask
                // Tyro for the authoritative status of the Pay Request.
                async function checkPaymentResult() {
                    try {
                        var payRequest = await tyro.fetchPayRequest();
                        if (payRequest.status === 'SUCCESS') {
                            // Notify Swift → will show native confirmation screen.
                            window.webkit.messageHandlers.paymentResult.postMessage({
                                status: 'SUCCESS'
                            });
                        } else {
                            // Non-success status (e.g. FAILED, VOIDED).
                            window.webkit.messageHandlers.paymentResult.postMessage({
                                status: payRequest.status,
                                error: 'Payment ' + payRequest.status.toLowerCase()
                                     + '. Please try again.'
                            });
                        }
                    } catch (err) {
                        notifySwiftError(err);
                    }
                    setSubmittingOverlay(false);
                }

                // ─── Helper: Notify Swift of an error ───
                // Formats the error and posts it to the Swift message handler.
                // This causes the native error screen to appear.
                function notifySwiftError(error) {
                    var msg = error && error.errorCode
                        ? '(' + error.errorCode + ') ' + error.message
                        : (error ? error.toString() : 'An unknown error occurred.');
                    // Also show inline so the user sees it in the WebView briefly.
                    var el = document.getElementById('error-message');
                    el.textContent = msg;
                    el.style.display = 'block';
                    // Post to Swift → will show native error screen.
                    window.webkit.messageHandlers.paymentResult.postMessage({
                        status: 'ERROR',
                        error: msg
                    });
                }

                function hideError() {
                    document.getElementById('error-message').style.display = 'none';
                }

                function setSubmitLoading(state) {
                    var btn = document.getElementById('pay-form-submit');
                    btn.disabled = !!state;
                    btn.textContent = state ? 'Processing...' : 'Submit Payment';
                }

                function setSubmittingOverlay(state) {
                    document.getElementById('submitting-overlay').style.display =
                        state ? 'flex' : 'none';
                }
            </script>
        </body>
        </html>
        """
    }
}
