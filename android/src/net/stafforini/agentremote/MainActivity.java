package net.stafforini.agentremote;

import android.Manifest;
import android.app.Activity;
import android.content.ActivityNotFoundException;
import android.content.ClipData;
import android.content.Intent;
import android.content.SharedPreferences;
import net.stafforini.mobilebridge.MobileView;
import net.stafforini.mobilebridge.MobileAccess;
import android.net.Uri;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.provider.Settings;
import android.view.Gravity;
import android.view.View;
import android.view.inputmethod.EditorInfo;
import android.view.inputmethod.InputMethodManager;
import android.webkit.RenderProcessGoneDetail;
import android.webkit.JavascriptInterface;
import android.webkit.ValueCallback;
import android.webkit.WebChromeClient;
import android.webkit.WebResourceError;
import android.webkit.WebResourceRequest;
import android.webkit.WebView;
import android.webkit.WebViewClient;
import android.widget.Button;
import android.widget.EditText;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.widget.ProgressBar;
import android.widget.TextView;
import android.window.OnBackInvokedCallback;
import android.window.OnBackInvokedDispatcher;
import org.json.JSONObject;

/**
 * Shows the single page at the server address the user entered, and
 * no other page.
 *
 * <p>The address is asked for on first launch, pre-filled with
 * {@link BuildConfig#BASE_URL} when the build named one, and must be a
 * Tailscale address, since the page is served over plain HTTP that only
 * the tailnet encrypts.  The WebView cannot be used as a general browser:
 * a tapped http or https link to another origin goes to the browser, and
 * any other navigation away from the page is silently dropped.
 */
public class MainActivity extends Activity {
  private static final String KEY_URL = Notifications.KEY_URL;
  private static final int DEFAULT_PORT = 8444;
  private MobileAccess access;

  /** The session a tapped notification asks to open, and its name. */
  static final String EXTRA_SESSION = "session";
  static final String EXTRA_NAME = "name";

  /** The page's address, or null until the user has entered one. */
  private Uri base;

  /**
   * How long an explicit load may take before it counts as failed.  An
   * unreachable Tailscale peer drops packets rather than refusing them,
   * so without this the WebView waits minutes for TCP to give up.
   */
  private static final long LOAD_TIMEOUT_MS = 15_000;

  private static final int REQUEST_FILES = 1;
  private static final int REQUEST_NOTIFY = 2;

  /** The mode awaiting the notification permission, while it is asked for. */
  private String requestedMode;

  /** A session to open once the page has loaded, or null. */
  private Intent pendingOpen;
  private boolean pageLoaded;
  private long navigation;
  private boolean checkingPage;

  /** Awaits the files the system picker returns, while it is open. */
  private ValueCallback<Uri[]> filesCallback;

  private WebView web;
  private View errorView;
  private TextView errorMessage;
  private View loadingView;
  private TextView loadingMessage;
  private View setupView;
  private EditText setupInput;
  private TextView setupError;
  private final Handler handler = new Handler(Looper.getMainLooper());
  private final Runnable loadTimeout = this::onLoadTimeout;
  private String failedUrl;
  private boolean backCallbackRegistered;
  private final OnBackInvokedCallback goBack = () -> web.goBack();

  @Override
  protected void onCreate(Bundle state) {
    super.onCreate(state);
    access = new MobileAccess(this, "Agents");
    getWindow().addFlags(android.view.WindowManager.LayoutParams.FLAG_SECURE);

    FrameLayout root = new FrameLayout(this);
    web = new WebView(this);
    MobileView.configure(root, web, true);
    web.setWebViewClient(new Client());
    web.setWebChromeClient(new FilePicker());
    web.addJavascriptInterface(new Bridge(), "AgentApp");
    root.addView(web);

    errorView = buildErrorView();
    errorView.setVisibility(View.GONE);
    root.addView(errorView);

    loadingView = buildLoadingView();
    loadingView.setVisibility(View.GONE);
    root.addView(loadingView);

    setupView = buildSetupView();
    setupView.setVisibility(View.GONE);
    root.addView(setupView);

    setContentView(root);
    pendingOpen = sessionIntent(getIntent());
    String saved = prefs().getString(KEY_URL, "");
    if (!saved.startsWith("https://")) saved = BuildConfig.BASE_URL;
    try {
      setBase(parseAddress(saved));
    } catch (IllegalArgumentException error) {
      showSetup();
      return;
    }
    prefs().edit().putString(KEY_URL, base.toString()).apply();
    Notifications.sync(this);
    load(base.toString());
  }

  private SharedPreferences prefs() {
    return Notifications.prefs(this);
  }

  /** INTENT, when it is a tapped notification naming a session, else null. */
  private static Intent sessionIntent(Intent intent) {
    return intent != null && intent.hasExtra(EXTRA_SESSION) ? intent : null;
  }

  @Override
  protected void onNewIntent(Intent intent) {
    super.onNewIntent(intent);
    setIntent(intent);
    pendingOpen = sessionIntent(intent);
    if (pageLoaded) {
      openPending();
    }
  }

  /** Have the page open the session a tapped notification named. */
  private void openPending() {
    if (pendingOpen == null) {
      return;
    }
    String id = pendingOpen.getStringExtra(EXTRA_SESSION);
    String name = pendingOpen.getStringExtra(EXTRA_NAME);
    pendingOpen = null;
    web.evaluateJavascript("window.agentOpenSession && agentOpenSession("
        + JSONObject.quote(id) + ", " + JSONObject.quote(name == null ? id : name)
        + ")", null);
  }

  /** Tell the page that the notification mode is now MODE. */
  private void reportMode(String mode) {
    web.evaluateJavascript("window.agentNotifyModeChanged && agentNotifyModeChanged("
        + JSONObject.quote(mode) + ")", null);
  }

  @Override
  public void onRequestPermissionsResult(int request, String[] permissions,
                                         int[] results) {
    super.onRequestPermissionsResult(request, permissions, results);
    if (request != REQUEST_NOTIFY || requestedMode == null) {
      return;
    }
    String mode = requestedMode;
    requestedMode = null;
    if (Notifications.permitted(this)) {
      Notifications.setMode(this, mode);
      Notifications.sync(this);
    } else if (!shouldShowRequestPermissionRationale(
        Manifest.permission.POST_NOTIFICATIONS)) {
      // Android no longer asks once the user has refused twice; only the
      // app's notification settings can allow it then.
      startActivity(new Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
          .putExtra(Settings.EXTRA_APP_PACKAGE, getPackageName()));
    }
    reportMode(Notifications.mode(this));
  }

  /** What the page may ask of the app, as {@code window.AgentApp}. */
  private class Bridge {
    /** The notification mode: "off", "visual" or "sound". */
    @JavascriptInterface
    public String notifyMode() {
      return Notifications.mode(MainActivity.this);
    }

    /**
     * Switch notifications to MODE and return the mode now in effect.
     * Without the permission to notify, the mode stays as it was while
     * Android asks for it, and the page hears the outcome through
     * {@code agentNotifyModeChanged}.
     */
    @JavascriptInterface
    public String setNotifyMode(String mode) {
      Activity a = MainActivity.this;
      if (!Notifications.OFF.equals(mode) && !Notifications.VISUAL.equals(mode)
          && !Notifications.SOUND.equals(mode)) {
        return Notifications.mode(a);
      }
      if (!Notifications.OFF.equals(mode) && !Notifications.permitted(a)) {
        handler.post(() -> {
          requestedMode = mode;
          requestPermissions(new String[] {Manifest.permission.POST_NOTIFICATIONS},
              REQUEST_NOTIFY);
        });
        return Notifications.mode(a);
      }
      Notifications.setMode(a, mode);
      handler.post(() -> Notifications.sync(a));
      return mode;
    }

    /** Note that the page shows session ID, or none when ID is empty. */
    @JavascriptInterface
    public void setViewing(String id) {
      Notifications.viewing = id == null || id.isEmpty() ? null : id;
      if (Notifications.viewing != null) {
        Notifications.dismiss(MainActivity.this, Notifications.viewing);
      }
    }
  }

  private void setBase(Uri uri) {
    base = uri;
    loadingMessage.setText("Connecting to " + uri);
    errorMessage.setText("Cannot reach " + uri
        + "\n\nIs the computer awake, on Tailscale, and serving the page?");
  }

  private View buildSetupView() {
    LinearLayout box = new LinearLayout(this);
    box.setOrientation(LinearLayout.VERTICAL);
    box.setGravity(Gravity.CENTER);
    int pad = (int) (24 * getResources().getDisplayMetrics().density);
    box.setPadding(pad, pad, pad, pad);

    TextView msg = new TextView(this);
    msg.setGravity(Gravity.CENTER);
    msg.setTextSize(18);
    msg.setText("Server address\n\nThe Tailscale address of the computer "
        + "running agent-remote-mode, such as computer.example.ts.net:8444.");
    box.addView(msg);

    setupInput = new EditText(this);
    setupInput.setSingleLine(true);
    setupInput.setHint("computer.example.ts.net:" + DEFAULT_PORT);
    setupInput.setInputType(android.text.InputType.TYPE_CLASS_TEXT
        | android.text.InputType.TYPE_TEXT_VARIATION_URI);
    setupInput.setImeOptions(EditorInfo.IME_ACTION_GO);
    setupInput.setOnEditorActionListener((v, action, event) -> {
      saveSetup();
      return true;
    });
    LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
        LinearLayout.LayoutParams.MATCH_PARENT,
        LinearLayout.LayoutParams.WRAP_CONTENT);
    lp.topMargin = pad;
    box.addView(setupInput, lp);

    setupError = new TextView(this);
    setupError.setGravity(Gravity.CENTER);
    setupError.setTextColor(0xFFFF6B6B);
    box.addView(setupError);

    Button connect = new Button(this);
    connect.setText("Connect");
    connect.setOnClickListener(v -> saveSetup());
    LinearLayout.LayoutParams blp = new LinearLayout.LayoutParams(
        LinearLayout.LayoutParams.WRAP_CONTENT,
        LinearLayout.LayoutParams.WRAP_CONTENT);
    blp.topMargin = pad;
    box.addView(connect, blp);
    return box;
  }

  private void showSetup() {
    invalidatePage();
    handler.removeCallbacks(loadTimeout);
    failedUrl = null;
    web.stopLoading();
    web.setVisibility(View.INVISIBLE);
    loadingView.setVisibility(View.GONE);
    errorView.setVisibility(View.GONE);
    setupError.setText("");
    setupInput.setText(base != null ? base.toString() : BuildConfig.BASE_URL);
    setupView.setVisibility(View.VISIBLE);
  }

  private void saveSetup() {
    Uri uri;
    try {
      uri = parseAddress(setupInput.getText().toString());
    } catch (IllegalArgumentException e) {
      setupError.setText(e.getMessage());
      return;
    }
    prefs().edit().putString(KEY_URL, uri.toString()).apply();
    // The service listens to the address it started with.
    stopService(new Intent(this, NotifyService.class));
    Notifications.sync(this);
    getSystemService(InputMethodManager.class)
        .hideSoftInputFromWindow(setupInput.getWindowToken(), 0);
    setBase(uri);
    setupView.setVisibility(View.GONE);
    web.clearHistory();
    load(uri.toString());
  }

  /** Only the dedicated private HTTPS origin can serve the main frame. */
  static Uri parseAddress(String text) {
    String t = text.trim().toLowerCase(java.util.Locale.ROOT);
    if (!t.contains("://")) t = "https://" + t;
    if (!t.matches("https://[a-z0-9.-]+(:[0-9]{1,5})?/?"))
      throw new IllegalArgumentException("Enter the private HTTPS name and port.");
    Uri u = Uri.parse(t);
    int port = u.getPort() != -1 ? u.getPort() : DEFAULT_PORT;
    return Uri.parse("https://" + u.getHost() + ":" + port + "/");
  }

  private View buildLoadingView() {
    LinearLayout box = new LinearLayout(this);
    box.setOrientation(LinearLayout.VERTICAL);
    box.setGravity(Gravity.CENTER);
    box.addView(new ProgressBar(this));
    loadingMessage = new TextView(this);
    loadingMessage.setGravity(Gravity.CENTER);
    loadingMessage.setTextSize(18);
    box.addView(loadingMessage);
    return box;
  }

  /** Load URL behind the connecting screen, failing after a timeout. */
  private void load(String url) {
    showLoading();
    web.loadUrl(url);
  }

  private void invalidatePage() {
    navigation++;
    pageLoaded = false;
    checkingPage = false;
    access.detach();
  }

  /** Keep the deadline until the current document is functional and drawable. */
  private void showLoading() {
    invalidatePage();
    failedUrl = null;
    errorView.setVisibility(View.GONE);
    web.setVisibility(View.INVISIBLE);
    loadingView.setVisibility(View.VISIBLE);
    handler.removeCallbacks(loadTimeout);
    handler.postDelayed(loadTimeout, LOAD_TIMEOUT_MS);
  }

  private void showPage() {
    handler.removeCallbacks(loadTimeout);
    loadingView.setVisibility(View.GONE);
    errorView.setVisibility(View.GONE);
    web.setVisibility(View.VISIBLE);
  }

  private void showError(String url) {
    invalidatePage();
    handler.removeCallbacks(loadTimeout);
    failedUrl = url;
    loadingView.setVisibility(View.GONE);
    web.setVisibility(View.INVISIBLE);
    errorView.setVisibility(View.VISIBLE);
  }

  private void onLoadTimeout() {
    showError(base.toString());
    web.stopLoading();
  }

  private View buildErrorView() {
    LinearLayout box = new LinearLayout(this);
    box.setOrientation(LinearLayout.VERTICAL);
    box.setGravity(Gravity.CENTER);
    int pad = (int) (24 * getResources().getDisplayMetrics().density);
    box.setPadding(pad, pad, pad, pad);

    errorMessage = new TextView(this);
    errorMessage.setGravity(Gravity.CENTER);
    errorMessage.setTextSize(18);
    box.addView(errorMessage);

    Button retry = new Button(this);
    retry.setText("Retry");
    retry.setOnClickListener(v -> retry());
    LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
        LinearLayout.LayoutParams.WRAP_CONTENT,
        LinearLayout.LayoutParams.WRAP_CONTENT);
    lp.topMargin = pad;
    box.addView(retry, lp);

    Button change = new Button(this);
    change.setText("Change address");
    change.setOnClickListener(v -> showSetup());
    box.addView(change, lp);
    return box;
  }

  private void retry() {
    load(failedUrl != null ? failedUrl : base.toString());
  }

  @Override
  protected void onResume() {
    super.onResume();
    Notifications.appVisible = true;
    web.onResume();
    access.resume();
    if (failedUrl != null) {
      retry();
    }
  }

  @Override
  protected void onPause() {
    Notifications.appVisible = false;
    access.pause();
    web.onPause();
    super.onPause();
  }

  @Override
  protected void onSaveInstanceState(Bundle out) {
    super.onSaveInstanceState(out);

  }

  @Override
  protected void onDestroy() {
    handler.removeCallbacks(loadTimeout);
    navigation++;
    access.destroy();
    web.destroy();
    super.onDestroy();
  }

  /** Intercept Back only while the WebView has history to go back to. */
  private void updateBackCallback() {
    boolean want = web.canGoBack();
    if (want == backCallbackRegistered) {
      return;
    }
    OnBackInvokedDispatcher d = getOnBackInvokedDispatcher();
    if (want) {
      d.registerOnBackInvokedCallback(
          OnBackInvokedDispatcher.PRIORITY_DEFAULT, goBack);
    } else {
      d.unregisterOnBackInvokedCallback(goBack);
    }
    backCallbackRegistered = want;
  }

  private boolean sameOrigin(Uri u) {
    return MobileView.sameOrigin(base, u);
  }

  /** Hand URI to the browser if it is an http or https address. */
  private void openInBrowser(Uri uri) {
    String scheme = String.valueOf(uri.getScheme());
    if (!scheme.equalsIgnoreCase("http") && !scheme.equalsIgnoreCase("https")) {
      return;
    }
    try {
      startActivity(new Intent(Intent.ACTION_VIEW, uri)
          .addCategory(Intent.CATEGORY_BROWSABLE));
    } catch (ActivityNotFoundException e) {
      // Nothing can open it, so the tap does nothing.
    }
  }

  @Override
  protected void onActivityResult(int request, int result, Intent data) {
    super.onActivityResult(request, result, data);
    if (request == REQUEST_FILES && filesCallback != null) {
      filesCallback.onReceiveValue(pickedFiles(result, data));
      filesCallback = null;
    }
  }

  /**
   * Returns the files a picker chose.  A picker allowing several files
   * returns them as clip data, which {@code parseResult} does not read.
   */
  private static Uri[] pickedFiles(int result, Intent data) {
    ClipData clip = data == null ? null : data.getClipData();
    if (result != RESULT_OK || clip == null) {
      return WebChromeClient.FileChooserParams.parseResult(result, data);
    }
    Uri[] files = new Uri[clip.getItemCount()];
    for (int i = 0; i < files.length; i++) {
      files[i] = clip.getItemAt(i).getUri();
    }
    return files;
  }

  /** Opens the system picker for the page's file inputs. */
  private class FilePicker extends WebChromeClient {
    @Override
    public boolean onShowFileChooser(WebView view, ValueCallback<Uri[]> callback,
                                     FileChooserParams params) {
      if (filesCallback != null) {
        filesCallback.onReceiveValue(null);
      }
      filesCallback = callback;
      try {
        startActivityForResult(params.createIntent(), REQUEST_FILES);
      } catch (ActivityNotFoundException e) {
        filesCallback = null;
        return false;
      }
      return true;
    }
  }

  private class Client extends WebViewClient {
    @Override
    public android.webkit.WebResourceResponse shouldInterceptRequest(WebView view,
        WebResourceRequest req) {
      if (req.isForMainFrame() && !req.isRedirect() && "GET".equals(req.getMethod())
          && req.getUrl().equals(base)) return null;
      return new android.webkit.WebResourceResponse("text/plain", "utf-8", 403, "Forbidden",
          null, new java.io.ByteArrayInputStream(new byte[0]));
    }

    @Override
    public boolean shouldOverrideUrlLoading(WebView view,
                                            WebResourceRequest req) {
      if (req.getUrl().equals(base)) {
        return false;
      }
      if (req.isForMainFrame() && req.hasGesture()) {
        openInBrowser(req.getUrl());
      }
      return true;
    }

    @Override
    public void onPageStarted(WebView view, String url, android.graphics.Bitmap favicon) {
      // Includes the reload after pairing and an update initiated by the page.
      if (base.toString().equals(url) && failedUrl == null && !setupView.isShown()) {
        showLoading();
      }
    }

    @Override
    public void onReceivedError(WebView view, WebResourceRequest req,
                                WebResourceError err) {
      if (req.isForMainFrame() && req.getUrl().equals(base)) showError(base.toString());
    }

    @Override
    public void onReceivedHttpError(WebView view, WebResourceRequest req,
                                    android.webkit.WebResourceResponse response) {
      if (req.isForMainFrame() && req.getUrl().equals(base)) showError(base.toString());
    }

    @Override
    public void onPageFinished(WebView view, String url) {
      if (failedUrl != null || pageLoaded || checkingPage || setupView.isShown()
          || !base.toString().equals(url) || !url.equals(view.getUrl())) return;
      // A commit also fires for a blank document. Only attach the private
      // channel to a complete Agents page, once per top-level navigation.
      checkingPage = true;
      long stamp = navigation;
      view.evaluateJavascript("document.readyState==='complete' && typeof refreshList==='function'"
          + " && typeof mobile!=='undefined' && typeof mobile.request==='function'"
          + " && !!document.querySelector('#list-view.active #list')"
          + " && document.getElementById('list-new')?.offsetHeight>0", ready -> {
        if (stamp != navigation) return;
        if (!"true".equals(ready)) {
          showError(base.toString());
          return;
        }
        view.postVisualStateCallback(stamp, new WebView.VisualStateCallback() {
          @Override public void onComplete(long requestId) {
            if (navigation != requestId || !url.equals(view.getUrl())) return;
            showPage();
            pageLoaded = true;
            checkingPage = false;
            access.connect(view, base);
            openPending();
          }
        });
      });
    }

    @Override
    public void doUpdateVisitedHistory(WebView view, String url,
                                       boolean isReload) {
      updateBackCallback();
    }

    @Override
    public boolean onRenderProcessGone(WebView view,
                                       RenderProcessGoneDetail detail) {
      // The WebView is unusable once its renderer dies; start afresh
      // rather than letting the default handler kill the app.
      recreate();
      return true;
    }
  }
}
