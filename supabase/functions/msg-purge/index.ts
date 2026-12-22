// DOCPHARMA : efface définitivement les messages et les fichiers de la messagerie de plus de 3 mois.
// Appelée à l'ouverture de l'application par tout compte connecté. Elle ne prend aucun paramètre :
// la durée est fixée dans la base (008_messagerie_conservation.sql).
import { createClient } from "npm:@supabase/supabase-js@2.49.4";

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, "Content-Type": "application/json" } });

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "Méthode non autorisée" }, 405);

  const admin = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {
    auth: { persistSession: false },
  });
  const token = (req.headers.get("Authorization") ?? "").replace("Bearer ", "");
  const { data: { user } } = await admin.auth.getUser(token);
  if (!user) return json({ error: "Non connecté" }, 401);

  const files = await admin.rpc("dp_msg_purge_files");
  if (files.error) return json({ error: files.error.message }, 500);
  const paths = files.data as string[];
  if (paths.length) {
    const { error } = await admin.storage.from("dp-msg-files").remove(paths);
    if (error) return json({ error: error.message }, 500);
  }
  const messages = await admin.rpc("dp_msg_purge");
  if (messages.error) return json({ error: messages.error.message }, 500);
  return json({ files: paths.length, messages: messages.data });
});
