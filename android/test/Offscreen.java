// SPDX-License-Identifier: GPL-3.0-or-later
package net.stafforini.agentremote.preview;

import android.app.Activity;
import android.app.Application;
import android.app.Instrumentation;
import android.app.Presentation;
import android.content.Context;
import android.content.Intent;
import android.graphics.SurfaceTexture;
import android.hardware.display.DisplayManager;
import android.hardware.display.VirtualDisplay;
import android.os.Binder;
import android.os.Bundle;
import android.os.SystemClock;
import android.view.Surface;
import android.view.View;
import android.view.ViewGroup;
import android.view.WindowManager;
import android.webkit.WebView;
import android.widget.FrameLayout;
import java.util.concurrent.*;

public final class Offscreen extends Instrumentation {
  SurfaceTexture texture;
  Surface surface;
  VirtualDisplay virtual;
  Presentation presentation;
  Activity activity;
  FrameLayout root;
  boolean resumed;
  String stage;
  String test;
  @Override public void onCreate(Bundle args) {
    test=args.getString("test","cover");
    start();
  }
  <T> T ui(Callable<T> fn) throws Exception {
    FutureTask<T> task=new FutureTask<>(fn);
    runOnMainSync(task);
    return task.get();
  }
  void setup(int width, int height) throws Exception {
    Context ctx=getTargetContext();
    texture = new SurfaceTexture(false);
    texture.setDefaultBufferSize(width*2,height*2);
    surface = new Surface(texture);
    virtual=ctx.getSystemService(DisplayManager.class).createVirtualDisplay(
      "Agents tests",width*2,height*2,320,surface,
      DisplayManager.VIRTUAL_DISPLAY_FLAG_OWN_CONTENT_ONLY | DisplayManager.VIRTUAL_DISPLAY_FLAG_PRESENTATION);
    if (virtual.getDisplay().getDisplayId()==0) throw new RuntimeException("not isolated");
    presentation = new Presentation(ctx,virtual.getDisplay());
    presentation.getWindow().addFlags(WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE
      |WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE);
    // Run the actual lifecycle with the activity's content attached only to
    // this presentation. Never launch an activity on the user's display.
    Intent intent=new Intent(ctx,MainActivity.class);
    activity=newActivity(MainActivity.class,presentation.getContext(),new Binder(),
        (Application)ctx.getApplicationContext(),intent,
        ctx.getPackageManager().getActivityInfo(intent.getComponent(),0),"Agents",null,null,null);
    callActivityOnCreate(activity,null);
    if ((activity.getWindow().getAttributes().flags & WindowManager.LayoutParams.FLAG_SECURE)!=0)
      throw new AssertionError("Agents must allow screenshots on every screen");
    ViewGroup content=activity.findViewById(android.R.id.content);
    root=(FrameLayout)content.getChildAt(0);
    content.removeView(root);
    presentation.setContentView(root);
    presentation.show();
    callActivityOnStart(activity);
    callActivityOnResume(activity);
    resumed=true;
  }
  boolean visible(View v) {
    return v.isShown() && v.getWidth()>0 && v.getHeight()>0;
  }
  void await(String name,int seconds,Callable<Boolean> condition) throws Exception {
    stage=name;
    long end=SystemClock.uptimeMillis()+seconds*1000L;
    do {
      if(ui(condition))return;
      Thread.sleep(100);
    } while(SystemClock.uptimeMillis()<end);
    throw new TimeoutException(name);
  }
  String js(String code) throws Exception {
    CompletableFuture<String> f=new CompletableFuture<>();
    ui(()->{
      WebView web=(WebView)root.getChildAt(0);
      web.evaluateJavascript(code,f::complete);
      return null;
    });
    return f.get(4,TimeUnit.SECONDS);
  }
  void check(String name,String expression) throws Exception {
    stage=name;
    for(int i=0;i<55;i++) {
      if("true".equals(js("!!("+expression+")"))) return;
      Thread.sleep(150);
    }
    throw new Exception("Timeout");
  }
  void tearDownDisplay() {
    if (resumed) callActivityOnPause(activity);
    if (presentation!=null) presentation.dismiss();
    if (virtual!=null) virtual.release();
    if (surface!=null) surface.release();
    if (texture!=null) texture.release();
  }
  @Override public void onStart() {
    Bundle result=new Bundle();
    boolean ok=false;
    try {
      stage="private display";
      boolean wide=test.equals("wide");
      PreviewChannel.empty=!wide;
      ui(()->{setup(wide?820:345,880);return null;});
      if (!wide) {
        await("a blank page must offer Retry",6,()->visible(root.getChildAt(1)));
        ui(()->((ViewGroup)root.getChildAt(1)).getChildAt(1).performClick());
      }
      await("first document",12,()->PreviewChannel.pages>0 && visible(root.getChildAt(0)));
      check("pair dialog","document.querySelector('dialog[open] button')");
      int before=ui(()->PreviewChannel.pages);
      js("document.querySelector('dialog[open] button').click()");
      await("paired document",10,()->PreviewChannel.pages>before);
      String list="!document.hidden && document.querySelectorAll('#list .card').length===9"
          +" && document.querySelector('#list .card').getBoundingClientRect().height>0"
          +" && document.querySelector('#list-view.active header').offsetHeight>0"
          +" && !document.querySelector('dialog[open]')";
      check("nine visible cards",list);
      int polls=ui(()->PreviewChannel.polls);
      ui(()->{callActivityOnPause(activity);resumed=false;return null;});
      ui(()->{callActivityOnResume(activity);resumed=true;return null;});
      check("return from another app",list);
      await("list updates",8,()->PreviewChannel.polls>polls);
      check("visible after refresh",list);
      result.putString("passed",test);
      ok=true;
    } catch(Throwable problem) {
      result.putString("type",problem.getClass().getSimpleName());
      result.putString("where",stage);
      result.putInt("pages",PreviewChannel.pages);
      result.putInt("polls",PreviewChannel.polls);
      try {
        result.putString("checks",js("[document.readyState,document.hidden,innerWidth,innerHeight,"
            +"document.querySelectorAll('.card').length,document.querySelector('header')?.offsetHeight,"
            +"document.getElementById('list-status')?.textContent]"));
      } catch(Throwable unavailable) { result.putString("checks","unavailable"); }
    } finally {
      runOnMainSync(this::tearDownDisplay);
      finish(ok?-1:0,result);
    }
  }
}
