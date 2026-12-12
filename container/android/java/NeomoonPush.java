/* Neomoon's push receiver: UnifiedPush messages become Android
   notifications while Emacs is closed.  build.sh copies this file into
   org/gnu/emacs and calls register from EmacsApplication.onCreate.

   The distributor (for example the ntfy app, on the server #433 uses)
   holds the connection, so Doze does not cut it.  The endpoint it gives
   is written to ~/.emacs.d/nm-remote/push-endpoint for the gateway.  A
   message is JSON {"title", "message", "target"}, or plain text; target
   is a query such as "region=main" or "role=manager&id=ID".  A tap opens
   neomoon://open?TARGET in Neomoon, with TARGET also in the extra
   net.dsktd.neomoon.TARGET; Lisp's nm-phone-intent opens it.  */

package org.gnu.emacs;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.ResolveInfo;
import android.net.Uri;
import android.os.Build;
import java.io.File;
import java.io.FileOutputStream;
import java.nio.charset.StandardCharsets;
import java.util.List;
import java.util.UUID;
import org.json.JSONObject;

public final class NeomoonPush extends BroadcastReceiver
{
  public static final String EXTRA_TARGET = "net.dsktd.neomoon.TARGET";
  private static final String UP = "org.unifiedpush.android.";
  private static final String CHANNEL = "neomoon-push";

  /* Ask the first UnifiedPush distributor for an endpoint.  Safe to
     repeat: the token stays the same, so the endpoint does too.  */

  public static void
  register (Context context)
  {
    try
      {
	SharedPreferences prefs
	  = context.getSharedPreferences ("neomoon-push", Context.MODE_PRIVATE);
	String token = prefs.getString ("token", null);
	Intent query = new Intent (UP + "distributor.REGISTER");
	List<ResolveInfo> found
	  = context.getPackageManager ().queryBroadcastReceivers (query, 0);

	if (found.isEmpty ())
	  return;

	if (token == null)
	  {
	    token = UUID.randomUUID ().toString ();
	    prefs.edit ().putString ("token", token).apply ();
	  }

	query.setPackage (found.get (0).activityInfo.packageName);
	query.putExtra ("token", token);
	query.putExtra ("application", context.getPackageName ());
	context.sendBroadcast (query);
      }
    catch (Exception e)
      {
	/* No push is not an error: Emacs still works without it.  */
      }
  }

  private static File
  endpointFile (Context context)
  {
    return new File (context.getFilesDir (), ".emacs.d/nm-remote/push-endpoint");
  }

  @Override
  public void
  onReceive (Context context, Intent intent)
  {
    String action = intent.getAction ();

    if (action == null)
      return;

    try
      {
	if (action.equals (UP + "connector.NEW_ENDPOINT"))
	  {
	    File file = endpointFile (context);
	    file.getParentFile ().mkdirs ();
	    try (FileOutputStream out = new FileOutputStream (file))
	      {
		out.write (intent.getStringExtra ("endpoint")
			   .getBytes (StandardCharsets.UTF_8));
	      }
	  }
	else if (action.equals (UP + "connector.UNREGISTERED"))
	  endpointFile (context).delete ();
	else if (action.equals (UP + "connector.MESSAGE"))
	  {
	    byte[] bytes = intent.getByteArrayExtra ("bytes");
	    String text = (bytes != null
			   ? new String (bytes, StandardCharsets.UTF_8)
			   : intent.getStringExtra ("message"));
	    if (text != null)
	      post (context, text);
	  }
      }
    catch (Exception e)
      {
	/* A bad message or a full disk loses one push, never the app.  */
      }
  }

  private static void
  post (Context context, String text)
  {
    String title = "Neomoon", body = text, target = "region=main";

    try
      {
	JSONObject json = new JSONObject (text);
	title = json.optString ("title", title);
	body = json.optString ("message", "");
	target = json.optString ("target", target);
      }
    catch (Exception e)
      {
	/* Plain text: the body as it is.  */
      }

    Intent open = new Intent (Intent.ACTION_VIEW,
			      Uri.parse ("neomoon://open?" + target));
    open.setClass (context, EmacsOpenActivity.class);
    open.putExtra (EXTRA_TARGET, target);
    open.addFlags (Intent.FLAG_ACTIVITY_NEW_TASK);
    int id = target.hashCode ();
    PendingIntent tap
      = PendingIntent.getActivity (context, id, open,
				   PendingIntent.FLAG_UPDATE_CURRENT
				   | PendingIntent.FLAG_IMMUTABLE);

    NotificationManager manager
      = (NotificationManager) context.getSystemService (Context.NOTIFICATION_SERVICE);
    Notification.Builder builder;

    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O)
      {
	manager.createNotificationChannel
	  (new NotificationChannel (CHANNEL, "Neomoon",
				    NotificationManager.IMPORTANCE_HIGH));
	builder = new Notification.Builder (context, CHANNEL);
      }
    else
      builder = new Notification.Builder (context);

    builder.setSmallIcon (R.drawable.emacs_wrench)
      .setContentTitle (title)
      .setContentText (body)
      .setContentIntent (tap)
      .setAutoCancel (true);
    manager.notify ("neomoon", id, builder.build ());
  }
};
