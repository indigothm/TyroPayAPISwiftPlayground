# Tyro Pay API — SwiftUI Integration Playground

A Swift Playground app demonstrating how to integrate the [Tyro Pay API](https://docs.connect.tyro.com/app/apis/pay/0.9) into a SwiftUI app using a `WKWebView` to host the TyroJS checkout form.

The app creates a test Pay Request via Tyro's sandbox API, renders the PCI-compliant card input form (with Apple Pay support) inside a WebView, and navigates to native SwiftUI confirmation or error screens based on the payment result.

## Screenshots

| Checkout Form | Filled Card Details | Payment Confirmation |
|:---:|:---:|:---:|
| ![Checkout form with Apple Pay and card fields](TyroPayAPISwiftPlayground.swiftpm/Screenshots/s1.png) | ![Form filled with test Visa card](TyroPayAPISwiftPlayground.swiftpm/Screenshots/s2.png) | ![Native payment successful screen](TyroPayAPISwiftPlayground.swiftpm/Screenshots/s3.png) |

## Architecture

The app follows a three-screen flow driven by a single `CheckoutPhase` enum:

```
Landing Page
    │
    ▼ [POST /connect/pay/demo/requests → paySecret]
    │
WebView Checkout (TyroJS)
    │
    ├── SUCCESS → Native Confirmation Screen → Done → Landing
    │
    └── ERROR   → Native Error Screen → Try Again → Landing
```

### Key Components

| File | Purpose |
|---|---|
| `MyApp.swift` | App entry point, architecture overview |
| `ContentView.swift` | Flow coordinator, landing page, confirmation & error screens |
| `TyroPayWebView.swift` | `UIViewRepresentable` wrapping `WKWebView` with the TyroJS checkout |

## How It Works

### 1. Create a Pay Request

When the user taps **Start Checkout**, the app calls Tyro's demo endpoint to create a sandbox Pay Request:

```swift
let url = URL(string: "https://api.tyro.com/connect/pay/demo/requests")!
var request = URLRequest(url: url)
request.httpMethod = "POST"
request.setValue("application/json", forHTTPHeaderField: "Content-Type")
request.httpBody = try JSONEncoder().encode(["test": true])

let (data, _) = try await URLSession.shared.data(for: request)
let response = try JSONDecoder().decode(PayRequestResponse.self, from: data)
// response.paySecret → "paysec_..."
```

> **Production note:** In a real app, this call should go to *your* backend server, which creates the Pay Request using your Tyro API key and returns the `paySecret` to the client. Never expose your API key in the app.

### 2. Load the TyroJS Checkout in a WebView

`TyroPayWebView` creates a `WKWebView` and loads a self-contained HTML page that:

1. Loads the TyroJS SDK from `https://pay.connect.tyro.com/v1/tyro.js`
2. Initialises the SDK with `Tyro({ liveMode: false })` (sandbox mode)
3. Calls `tyro.init(paySecret)` to bind the form to the Pay Request
4. Creates a styled card input form with Apple Pay and Google Pay options
5. On submission, calls `tyro.submitPay()` and checks the result via `tyro.fetchPayRequest()`

### 3. Bridge Results from JavaScript to Swift

The HTML page communicates results back to Swift using `WKScriptMessageHandler`:

```javascript
// JavaScript (inside the WebView)
window.webkit.messageHandlers.paymentResult.postMessage({
    status: 'SUCCESS'   // or 'ERROR' with an 'error' field
});
```

```swift
// Swift (Coordinator)
func userContentController(_ controller: WKUserContentController,
                           didReceive message: WKScriptMessage) {
    guard let body = message.body as? [String: Any],
          let status = body["status"] as? String else { return }

    if status == "SUCCESS" {
        onResult(.success)
    } else {
        let error = body["error"] as? String ?? "Unknown error"
        onResult(.failure(message: error))
    }
}
```

### 4. Show Native Result Screens

The `onResult` closure updates the `CheckoutPhase` state, which causes `ContentView` to render either:

- **`PaymentConfirmationView`** — a native SwiftUI screen with a green checkmark and "Done" button
- **`PaymentErrorView`** — a native SwiftUI screen with the error message and "Try Again" button

## Requirements

- Xcode 16+
- iOS 17+
- A signing team configured in Xcode (Signing & Capabilities)

## Getting Started

1. Clone the repository
2. Open `TyroPayAPISwiftPlayground.swiftpm` in Xcode
3. Select your development team in Signing & Capabilities
4. Run on a simulator or device
5. Tap **Start Checkout** and use the test card details below

## Test Card Details

| Field | Value |
|---|---|
| Card number | `4111 1111 1111 1111` |
| Name on card | Any name |
| Expiry date | Any future date (e.g. `10/27`) |
| Security code | `123` |

## Why WKWebView Instead of the New SwiftUI WebView?

The new `WebView` struct (WebKit for SwiftUI, WWDC 2025) only supports loading content via a `URL` or a `WebPage` object. It does not expose a `loadHTMLString(_:baseURL:)` equivalent, which is needed to inject our custom checkout HTML with the TyroJS `<script>` tag. We therefore use `WKWebView` wrapped in `UIViewRepresentable`.

## Resources

- [Tyro Pay API Documentation](https://docs.connect.tyro.com/app/apis/pay/0.9)
- [TyroJS SDK Reference](https://pay.connect.tyro.com/v1/tyro.js)
- [WKWebView Documentation](https://developer.apple.com/documentation/webkit/wkwebview)
- [WKScriptMessageHandler](https://developer.apple.com/documentation/webkit/wkscriptmessagehandler)

## License

This project is provided as a demonstration and tutorial. See the [Tyro Terms of Service](https://www.tyro.com/terms/) for terms regarding use of the Tyro Pay API.
