import { serve } from "https://deno.land/std@0.177.0/http/server.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";
import { timingSafeEqual } from "https://deno.land/std@0.177.0/crypto/timing_safe_equal.ts";

// Tank camera snapshots posted by the ReefLynk ESP32-CAM.
//
// Request:  POST, header X-Device-Key: <DEVICE_KEY>, Content-Type: image/jpeg, body = JPEG bytes
// Response: 201 {"path": "<user>/latest.jpg", "bytes": n}
//
// Same device-key auth as ingest-reading (deploy with --no-verify-jwt). Each upload replaces
//   <DEVICE_USER_ID>/latest.jpg        what the app shows
//   <DEVICE_USER_ID>/hourly/HH.jpg     one per UTC hour, so the last 24 h stay viewable
// so storage never grows past 25 files per user.

const BUCKET = "tank-snapshots";
const MAX_BYTES = 1_500_000; // UXGA at quality 10 is ~350 KB; anything bigger is not a frame

function json(body: unknown, status: number): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json" },
  });
}

serve(async (req: Request) => {
  if (req.method !== "POST") {
    return json({ error: "Method not allowed" }, 405);
  }

  const deviceKey = Deno.env.get("DEVICE_KEY");
  const userId = Deno.env.get("DEVICE_USER_ID");
  if (!deviceKey || !userId) {
    console.error("DEVICE_KEY or DEVICE_USER_ID is not set");
    return json({ error: "Not configured" }, 500);
  }

  const encoder = new TextEncoder();
  const expectedBytes = encoder.encode(deviceKey);
  const providedBytes = encoder.encode(req.headers.get("X-Device-Key") ?? "");
  if (
    expectedBytes.length !== providedBytes.length ||
    !timingSafeEqual(expectedBytes, providedBytes)
  ) {
    return json({ error: "Unauthorized" }, 401);
  }

  const bytes = new Uint8Array(await req.arrayBuffer());
  if (bytes.length < 4 || bytes.length > MAX_BYTES) {
    return json({ error: `Bad size: ${bytes.length}` }, 400);
  }
  // JPEG files start with FF D8 and end with FF D9
  if (bytes[0] !== 0xff || bytes[1] !== 0xd8) {
    return json({ error: "Not a JPEG" }, 400);
  }

  const supabase = createClient(
    Deno.env.get("SUPABASE_URL")!,
    Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
  );
  const hour = String(new Date().getUTCHours()).padStart(2, "0");
  const paths = [`${userId}/latest.jpg`, `${userId}/hourly/${hour}.jpg`];
  for (const path of paths) {
    const { error } = await supabase.storage.from(BUCKET).upload(path, bytes, {
      contentType: "image/jpeg",
      upsert: true,
      cacheControl: "60",
    });
    if (error) {
      console.error(`Upload to ${path} failed:`, error);
      return json({ error: "Upload failed" }, 500);
    }
  }

  return json({ path: paths[0], bytes: bytes.length }, 201);
});
