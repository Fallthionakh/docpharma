// DOCPHARMA : création, modification de comptes et réinitialisation de mot de passe.
// Appelée par l'application avec le jeton du compte connecté. Seul un super admin
// ou le pharmacien titulaire de la pharmacie concernée peut agir.
import { createClient } from "npm:@supabase/supabase-js@2.49.4";

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, "Content-Type": "application/json" } });

function tempPassword() {
  const chars = "ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnpqrstuvwxyz23456789";
  const buf = new Uint32Array(10);
  crypto.getRandomValues(buf);
  return Array.from(buf, (n) => chars[n % chars.length]).join("") + "!7";
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "Méthode non autorisée" }, 405);

  const url = Deno.env.get("SUPABASE_URL")!;
  const admin = createClient(url, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });

  const token = (req.headers.get("Authorization") || "").replace("Bearer ", "");
  const { data: who, error: whoErr } = await admin.auth.getUser(token);
  if (whoErr || !who?.user) return json({ error: "Non connecté" }, 401);
  const caller = who.user.id;

  const { data: sa } = await admin.from("dp_super_admins").select("user_id").eq("user_id", caller).maybeSingle();
  const isSuper = !!sa;
  const managerOf = async (ph: string) => {
    if (isSuper) return true;
    const { data } = await admin.from("dp_pharmacy_members").select("role")
      .eq("user_id", caller).eq("pharmacy_id", ph).maybeSingle();
    return data?.role === "pharmacien";
  };

  let body: Record<string, string> = {};
  try { body = await req.json(); } catch { return json({ error: "Requête invalide" }, 400); }

  if (body.action === "create_user") {
    const email = String(body.email || "").trim().toLowerCase();
    const full_name = String(body.full_name || "").trim();
    const pharmacy_id = String(body.pharmacy_id || "");
    const role = body.role === "pharmacien" ? "pharmacien" : "assistant";
    if (!/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(email)) return json({ error: "Email invalide" }, 400);
    if (!full_name) return json({ error: "Le nom est obligatoire" }, 400);
    if (!(await managerOf(pharmacy_id))) return json({ error: "Vous ne gérez pas cette pharmacie" }, 403);

    const { data: found } = await admin.rpc("dp_user_id_by_email", { p_email: email });
    let userId = (found as string | null) || undefined;
    let password: string | null = null;
    if (userId) {
      // Compte déjà existant (autre application du même espace) : on crée seulement le profil DOCPHARMA.
      await admin.from("dp_profiles").upsert({ id: userId, full_name, email }, { onConflict: "id", ignoreDuplicates: true });
    } else {
      password = tempPassword();
      const { data, error } = await admin.auth.admin.createUser({
        email, password, email_confirm: true, user_metadata: { full_name },
      });
      if (error || !data.user) return json({ error: "Création impossible : " + (error?.message || "") }, 400);
      userId = data.user.id;
      await admin.from("dp_profiles").upsert({ id: userId, full_name, email, must_change_password: true }, { onConflict: "id" });
    }
    const { error: mErr } = await admin.from("dp_pharmacy_members")
      .upsert({ user_id: userId, pharmacy_id, role }, { onConflict: "user_id,pharmacy_id" });
    if (mErr) return json({ error: "Rattachement impossible : " + mErr.message }, 400);
    return json({ ok: true, user_id: userId, email, password, existing: !password });
  }

  if (body.action === "remove_member") {
    const userId = String(body.user_id || ""), pharmacy_id = String(body.pharmacy_id || "");
    if (!(await managerOf(pharmacy_id)) || userId === caller) return json({ error: "Action non autorisée" }, 403);
    await admin.from("dp_pharmacy_members").delete().eq("user_id", userId).eq("pharmacy_id", pharmacy_id);
    return json({ ok: true });
  }

  if (body.action === "update_member") {
    const userId = String(body.user_id || ""), pharmacy_id = String(body.pharmacy_id || "");
    if (!(await managerOf(pharmacy_id))) return json({ error: "Vous ne gérez pas cette pharmacie" }, 403);
    const { data: mem } = await admin.from("dp_pharmacy_members").select("role")
      .eq("user_id", userId).eq("pharmacy_id", pharmacy_id).maybeSingle();
    if (!mem) return json({ error: "Ce compte n'appartient pas à cette pharmacie" }, 404);
    const changes: string[] = [];

    const full_name = String(body.full_name ?? "").trim();
    if (body.full_name !== undefined) {
      if (!full_name) return json({ error: "Le nom est obligatoire" }, 400);
      const { error } = await admin.from("dp_profiles").update({ full_name }).eq("id", userId);
      if (error) return json({ error: error.message }, 400);
      changes.push("nom");
    }

    if (body.role !== undefined) {
      const role = body.role === "pharmacien" ? "pharmacien" : "assistant";
      if (role !== mem.role) {
        // Pas de changement de son propre rôle (évite de perdre l'accès à la gestion).
        if (userId === caller) return json({ error: "Vous ne pouvez pas changer votre propre rôle" }, 403);
        const { error } = await admin.from("dp_pharmacy_members").update({ role })
          .eq("user_id", userId).eq("pharmacy_id", pharmacy_id);
        if (error) return json({ error: error.message }, 400);
        changes.push("rôle");
      }
    }

    if (body.email !== undefined) {
      const email = String(body.email || "").trim().toLowerCase();
      const { data: prof } = await admin.from("dp_profiles").select("email").eq("id", userId).maybeSingle();
      if (email && email !== (prof?.email || "").toLowerCase()) {
        // L'email est l'identifiant de connexion, partagé avec les autres applications : super admin seulement.
        if (!isSuper) return json({ error: "Seul le super admin peut changer l'email de connexion" }, 403);
        if (!/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(email)) return json({ error: "Email invalide" }, 400);
        const { data: other } = await admin.rpc("dp_user_id_by_email", { p_email: email });
        if (other && other !== userId) return json({ error: "Cet email est déjà utilisé par un autre compte" }, 409);
        const { error } = await admin.auth.admin.updateUserById(userId, { email, email_confirm: true });
        if (error) return json({ error: "Changement d'email impossible : " + error.message }, 400);
        await admin.from("dp_profiles").update({ email }).eq("id", userId);
        changes.push("email");
      }
    }
    return json({ ok: true, changes });
  }

  if (body.action === "reset_password") {
    const userId = String(body.user_id || "");
    // Réservé au super admin : le compte peut aussi servir à d'autres applications du même espace.
    if (!isSuper || userId === caller) return json({ error: "Action non autorisée" }, 403);
    const password = tempPassword();
    const { error } = await admin.auth.admin.updateUserById(userId, { password });
    if (error) return json({ error: error.message }, 400);
    await admin.from("dp_profiles").update({ must_change_password: true }).eq("id", userId);
    return json({ ok: true, password });
  }

  return json({ error: "Action inconnue" }, 400);
});
