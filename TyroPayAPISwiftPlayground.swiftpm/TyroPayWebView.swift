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
//    receives the dictionary, parses the `status` and `errorType`
//    fields, and calls the `onResult` closure — which ultimately drives
//    the native SwiftUI navigation back in `ContentView`.
//
// ## 3-D Secure (3DS) Support
//
// TyroJS handles 3DS automatically. There are two flows:
//
// • **Frictionless flow** — The issuer authenticates the cardholder
//   silently using device fingerprinting. No user interaction required.
//
// • **Challenge flow** — The issuer shows a challenge (OTP, password,
//   biometric) inside an iframe or popup. Our `WKUIDelegate` and
//   `WKNavigationDelegate` support both:
//   - Iframes load inside the existing WKWebView (handled natively).
//   - Popup windows are caught by `webView(_:createWebViewWith:...)`,
//     which opens them in the same WKWebView.
//   - JavaScript alert/confirm/prompt dialogs (sometimes used by 3DS
//     challenge pages) are forwarded to native UIAlertControllers.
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
///     case .failure(let errorType, let errorCode, let message):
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

        // Allow JavaScript to open new windows. Some 3DS challenge
        // flows open a popup for bank authentication. Without this,
        // `window.open()` calls would silently fail.
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true

        // Register the JS → Swift message handler.
        // Any call to `window.webkit.messageHandlers.paymentResult.postMessage(...)`
        // in the HTML will be routed to the Coordinator.
        configuration.userContentController.add(
            context.coordinator,
            name: "paymentResult"
        )

        let webView = WKWebView(frame: .zero, configuration: configuration)

        // Set both delegates so the Coordinator can handle:
        // • Navigation events (allow iframes, handle failures)
        // • UI events (3DS popups, JS alert/confirm/prompt dialogs)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator

        // Store a reference so the Coordinator can load popup URLs
        // back into the same web view.
        context.coordinator.webView = webView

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
    // The Coordinator acts as three delegates:
    // • `WKScriptMessageHandler` — receives payment result messages
    //   from JavaScript.
    // • `WKNavigationDelegate`   — allows all navigations (SDK
    //   resources, 3DS iframes) and reports network failures.
    // • `WKUIDelegate`           — handles 3DS popup windows and
    //   JavaScript alert/confirm/prompt dialogs.

    class Coordinator: NSObject,
                       WKNavigationDelegate,
                       WKScriptMessageHandler,
                       WKUIDelegate {

        /// The closure to call when a payment result arrives from JS.
        private let onResult: (PaymentResult) -> Void

        /// Tracks whether we've already delivered a result, to avoid
        /// calling `onResult` multiple times for the same payment.
        private var hasDeliveredResult = false

        /// A weak reference to the WKWebView, used to load popup
        /// navigations (3DS challenge windows) in the same view.
        weak var webView: WKWebView?

        init(onResult: @escaping (PaymentResult) -> Void) {
            self.onResult = onResult
        }

        // MARK: WKScriptMessageHandler

        /// Called when JavaScript posts a message to the
        /// `"paymentResult"` handler.
        ///
        /// Expected message format from JS:
        /// ```json
        /// { "status": "SUCCESS" }
        /// // or
        /// {
        ///     "status": "ERROR",
        ///     "errorType": "CARD_ERROR",
        ///     "errorCode": "card.declined",
        ///     "error": "Your card was declined."
        /// }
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

            if status == "SUCCESS" {
                hasDeliveredResult = true
                onResult(.success)
            } else {
                hasDeliveredResult = true
                let errorType = body["errorType"] as? String ?? "UNKNOWN"
                let errorCode = body["errorCode"] as? String
                let errorMessage = body["error"] as? String
                    ?? "Payment was not successful (status: \(status))."
                onResult(.failure(
                    errorType: errorType,
                    errorCode: errorCode,
                    message: errorMessage
                ))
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

        /// Called when a navigation fails before the response is
        /// received (e.g. DNS lookup failure, no internet).
        func webView(
            _ webView: WKWebView,
            didFailProvisionalNavigation navigation: WKNavigation!,
            withError error: Error
        ) {
            deliverNetworkError(error)
        }

        /// Called when a navigation fails after the response started
        /// (e.g. connection dropped mid-download).
        func webView(
            _ webView: WKWebView,
            didFail navigation: WKNavigation!,
            withError error: Error
        ) {
            deliverNetworkError(error)
        }

        /// Converts a WKWebView navigation error into a structured
        /// PaymentResult and delivers it to SwiftUI.
        private func deliverNetworkError(_ error: Error) {
            guard !hasDeliveredResult else { return }

            // Ignore the "cancelled" error that fires when the user
            // navigates away or we load a new page intentionally.
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain,
               nsError.code == NSURLErrorCancelled {
                return
            }

            hasDeliveredResult = true
            onResult(.failure(
                errorType: "NETWORK_ERROR",
                errorCode: "webview.\(nsError.code)",
                message: error.localizedDescription
            ))
        }

        // MARK: WKUIDelegate — 3DS Popup Windows

        /// Called when JavaScript calls `window.open()` (e.g. a 3DS
        /// challenge page opening in a new window). We load the
        /// request in the existing WKWebView instead of spawning a
        /// separate window, which keeps everything in-app.
        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            // Load the popup URL in our main web view.
            if let request = navigationAction.request.url {
                webView.load(URLRequest(url: request))
            }
            // Return nil so WKWebView doesn't try to create a child.
            return nil
        }

        // MARK: WKUIDelegate — JavaScript Dialogs
        // Some 3DS challenge pages use alert(), confirm(), or prompt()
        // dialogs. WKWebView blocks these by default unless we handle
        // them in the UI delegate.

        /// Presents a native alert for JavaScript `alert()` calls.
        func webView(
            _ webView: WKWebView,
            runJavaScriptAlertPanelWithMessage message: String,
            initiatedByFrame frame: WKFrameInfo,
            completionHandler: @escaping @MainActor @Sendable () -> Void
        ) {
            let alert = UIAlertController(
                title: nil, message: message, preferredStyle: .alert
            )
            alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in
                completionHandler()
            })
            presentAlert(alert)
        }

        /// Presents a native confirm dialog for JavaScript `confirm()`.
        func webView(
            _ webView: WKWebView,
            runJavaScriptConfirmPanelWithMessage message: String,
            initiatedByFrame frame: WKFrameInfo,
            completionHandler: @escaping @MainActor @Sendable (Bool) -> Void
        ) {
            let alert = UIAlertController(
                title: nil, message: message, preferredStyle: .alert
            )
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in
                completionHandler(false)
            })
            alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in
                completionHandler(true)
            })
            presentAlert(alert)
        }

        /// Presents a native text input dialog for JavaScript `prompt()`.
        func webView(
            _ webView: WKWebView,
            runJavaScriptTextInputPanelWithPrompt prompt: String,
            defaultText: String?,
            initiatedByFrame frame: WKFrameInfo,
            completionHandler: @escaping @MainActor @Sendable (String?) -> Void
        ) {
            let alert = UIAlertController(
                title: nil, message: prompt, preferredStyle: .alert
            )
            alert.addTextField { textField in
                textField.text = defaultText
            }
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in
                completionHandler(nil)
            })
            alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in
                completionHandler(alert.textFields?.first?.text)
            })
            presentAlert(alert)
        }

        /// Helper to present a UIAlertController from the topmost
        /// view controller in the hierarchy.
        private func presentAlert(_ alert: UIAlertController) {
            guard let scene = UIApplication.shared.connectedScenes
                    .compactMap({ $0 as? UIWindowScene }).first,
                  var topController = scene.windows.first?.rootViewController else {
                return
            }
            while let presented = topController.presentedViewController {
                topController = presented
            }
            topController.present(alert, animated: true)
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
                        pollAttempts = 0; // Reset poll counter for new attempt.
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
                //
                // Some statuses are intermediate (the payment is still
                // in progress) and should NOT navigate away from the
                // WebView:
                //   • AWAITING_AUTHENTICATION — 3DS challenge in progress
                //   • PROCESSING             — Tyro is processing the payment
                //   • AWAITING_PAYMENT_INPUT  — Waiting for card details
                //
                // We poll up to 10 times (every 2 seconds) for these
                // intermediate states before giving up.

                var pollAttempts = 0;
                var maxPollAttempts = 10;

                async function checkPaymentResult() {
                    try {
                        var payRequest = await tyro.fetchPayRequest();
                        var status = payRequest.status;

                        if (status === 'SUCCESS') {
                            // Notify Swift → will show native confirmation screen.
                            window.webkit.messageHandlers.paymentResult.postMessage({
                                status: 'SUCCESS'
                            });
                            setSubmittingOverlay(false);
                        } else if (status === 'AWAITING_AUTHENTICATION'
                                || status === 'PROCESSING') {
                            // 3DS challenge or processing is still in progress.
                            // Wait and poll again — do NOT navigate away.
                            pollAttempts++;
                            if (pollAttempts < maxPollAttempts) {
                                setTimeout(checkPaymentResult, 2000);
                            } else {
                                // Timeout — the payment took too long to resolve.
                                setSubmittingOverlay(false);
                                window.webkit.messageHandlers.paymentResult.postMessage({
                                    status: 'ERROR',
                                    errorType: 'THREEDS_ERROR',
                                    errorCode: 'authentication.timeout',
                                    error: 'Payment authentication timed out. Please try again.'
                                });
                            }
                        } else if (status === 'AWAITING_PAYMENT_INPUT') {
                            // User hasn't completed input yet — just hide
                            // the overlay and let them continue.
                            setSubmittingOverlay(false);
                            setSubmitLoading(false);
                        } else {
                            // Terminal non-success status (FAILED, VOIDED, etc.).
                            setSubmittingOverlay(false);
                            window.webkit.messageHandlers.paymentResult.postMessage({
                                status: status,
                                errorType: 'CARD_ERROR',
                                errorCode: 'payment.' + status.toLowerCase(),
                                error: 'Payment ' + status.toLowerCase()
                                     + '. Please try again.'
                            });
                        }
                    } catch (err) {
                        setSubmittingOverlay(false);
                        notifySwiftError(err);
                    }
                }

                // ─── Helper: Notify Swift of an error ───
                // Extracts structured error information from the TyroJS
                // error object and posts it to the Swift message handler.
                //
                // TyroJS error objects typically have:
                //   • type      — Error category (e.g. "CARD_ERROR")
                //   • errorCode — Machine-readable code (e.g. "card.declined")
                //   • message   — Human-readable description
                //
                // This causes the native error screen to appear with
                // categorised guidance for the user.
                function notifySwiftError(error) {
                    var errorType = (error && error.type) ? error.type : 'UNKNOWN';
                    var errorCode = (error && error.errorCode) ? error.errorCode : null;
                    var msg = (error && error.message)
                        ? error.message
                        : (error ? error.toString() : 'An unknown error occurred.');

                    // Also show inline so the user sees it in the WebView briefly.
                    var el = document.getElementById('error-message');
                    el.textContent = errorCode ? '(' + errorCode + ') ' + msg : msg;
                    el.style.display = 'block';

                    // Post structured error to Swift → native error screen.
                    window.webkit.messageHandlers.paymentResult.postMessage({
                        status: 'ERROR',
                        errorType: errorType,
                        errorCode: errorCode,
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
