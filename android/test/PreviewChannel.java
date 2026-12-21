// SPDX-License-Identifier: GPL-3.0-or-later
package net.stafforini.agentremote.preview;

import android.app.Activity;
import android.net.Uri;
import android.webkit.*;
import org.json.*;

/** No network permission, device credentials, or real content. */
final class PreviewChannel {
  private static final String HOME = "https://agents.invalid:8444/";
  static volatile boolean empty;
  static int pages, polls;
  private WebMessagePort port;
  private boolean paired;
  PreviewChannel(Activity activity, String name) {
    if (!activity.getPackageName().equals("net.stafforini.agentremote.preview")
        || !BuildConfig.BASE_URL.equals(HOME)) throw new AssertionError();
  }
  void pause() {}
  void resume() {}
  void detach() { if (port != null) port.close(); port = null; }
  void destroy() { detach(); }

  static WebResourceResponse page(Activity a) {
    if (empty) {
      empty=false;
      return new WebResourceResponse("text/html","UTF-8",new java.io.ByteArrayInputStream(new byte[0]));
    }
    return new WebResourceResponse("text/html","UTF-8",a.getResources().openRawResource(R.raw.sessions));
  }

  private String reply(String raw) throws JSONException {
    JSONObject req = new JSONObject(raw);
    JSONObject result = new JSONObject().put("id",req.getInt("id"));
    String path = req.getString("path");
    if (path.equals("pair")) paired=true;
    if (!paired) return result.put("status",403).put("data","{}").toString();
    JSONObject data=new JSONObject();
    if (path.equals("/api/sessions")) {
      polls++;
      JSONArray rows=new JSONArray();
      for (int i=0;i<9;i++) rows.put(new JSONObject().put("id","session"+i)
          .put("name","Project:Task "+i).put("project","Project").put("backend","codex")
          .put("state","busy").put("effort","high").put("model","Model").put("notify",true)
          .put("changed",100+i).put("prompted",100+i));
      data.put("sessions",rows).put("notify",true);
    }
    return result.put("status",200).put("data",data.toString()).toString();
  }

  void connect(WebView web, Uri home) {
    if (!home.toString().equals(HOME)) throw new AssertionError();
    pages++;
    detach();
    WebMessagePort[] pair=web.createWebMessageChannel();
    port=pair[0];
    port.setWebMessageCallback(new WebMessagePort.WebMessageCallback() {
      @Override public void onMessage(WebMessagePort p,WebMessage m) {
        if (p!=port) return;
        try { p.postMessage(new WebMessage(reply(m.getData()))); }
        catch (JSONException e) { throw new AssertionError(e); }
      }
    });
    web.postWebMessage(new WebMessage("private-port",new WebMessagePort[]{pair[1]}),Uri.parse(HOME));
    port.postMessage(new WebMessage("ready"));
  }
}
