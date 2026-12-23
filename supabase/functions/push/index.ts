// DOCPHARMA : envoie les notifications en attente (013_notifications.sql). Déployée sous le nom « dp-push », sans
// vérification de jeton : elle est appelée par la base, ne prend aucun paramètre et ne renvoie aucune donnée.
// L'appeler sans raison ne fait que vider une file déjà prête.
import { createClient } from "npm:@supabase/supabase-js@2.49.4";
import webpush from "npm:web-push@3.6.7";

const SITE = "https://fallthionakh.github.io/docpharma/";

// Textes lisibles sur un écran verrouillé : jamais de nom, de lieu, de service ni de motif.
const RDV = "Ouvrez DOCPHARMA pour voir les détails.";
const TEXTS: Record<string, [title: string, body: string, view: string]> = {
  message: ["Nouveau message", "Ouvrez DOCPHARMA pour le lire.", "messages"],
  rdv_fixe: ["Rendez-vous fixé", RDV, "agenda"],
  rdv_modifie: ["Rendez-vous modifié", "Ouvrez DOCPHARMA pour vérifier la date.", "agenda"],
  rdv_annule: ["Rendez-vous annulé", RDV, "agenda"],
  rdv_demande: ["Demande de rendez-vous", RDV, "agenda"],
  rappel30: ["Rappel : rendez-vous dans un mois", RDV, "agenda"],
  rappel7: ["Rappel : rendez-vous dans une semaine", RDV, "agenda"],
  rappel3: ["Rappel : rendez-vous dans 3 jours", RDV, "agenda"],
  prendre30: ["Rappel : rendez-vous à prendre", RDV, "agenda"],
  prendre7: ["Rappel : rendez-vous à prendre", RDV, "agenda"],
  prendre3: ["Rappel : rendez-vous à prendre", RDV, "agenda"],
  essai: ["Les notifications fonctionnent", "Vous serez prévenu ici, même application fermée.", ""],
};

type Job = { id: number; sub_id: string; kind: string; endpoint: string; p256dh: string; auth: string; unread: number };

Deno.serve(async (req) => {
  if (req.method !== "POST") return new Response(null, { status: 405 });
  const admin = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {
    auth: { persistSession: false },
  });
  const rpc = async (name: string, args = {}) => {
    const { data, error } = await admin.rpc(name, args);
    if (error) throw new Error(`${name} : ${error.message}`);
    return data;
  };
  try {
    let [keys] = await rpc("dp_push_vapid");
    if (!keys) {
      const k = webpush.generateVAPIDKeys();
      [keys] = await rpc("dp_push_vapid", { p_public: k.publicKey, p_private: k.privateKey });
    }
    const vapidDetails = { subject: SITE, publicKey: keys.public_key, privateKey: keys.private_key };

    // Renvoie « done » (ne plus essayer), « gone » (appareil disparu) ou « retry »
    const send = async (j: Job) => {
      const t = TEXTS[j.kind];
      if (!t) return "done";
      try {
        const d = webpush.generateRequestDetails(
          { endpoint: j.endpoint, keys: { p256dh: j.p256dh, auth: j.auth } },
          JSON.stringify({ title: t[0], body: t[1], view: t[2], tag: j.kind, unread: j.unread }),
          { vapidDetails, TTL: 86400, urgency: "high", topic: j.kind },
        );
        const r = await fetch(d.endpoint, { method: "POST", headers: d.headers as HeadersInit, body: d.body as BodyInit,
          redirect: "manual", signal: AbortSignal.timeout(10000) });
        await r.body?.cancel();
        if (r.ok) return "done";
        console.warn("Envoi refusé", new URL(j.endpoint).host, r.status);
        if (r.status === 404 || r.status === 410) return "gone";
        return r.status === 429 || r.status >= 500 ? "retry" : "done";
      } catch (e) {
        console.warn("Envoi impossible", (e as Error).message);
        return "retry";
      }
    };

    for (let lot = 0; lot < 10; lot++) {
      const jobs: Job[] = await rpc("dp_push_claim");
      if (!jobs.length) break;
      const done: number[] = [], gone: string[] = [];
      for (let i = 0; i < jobs.length; i += 25) {
        await Promise.all(jobs.slice(i, i + 25).map(async (j) => {
          const r = await send(j);
          if (r === "done") done.push(j.id);
          if (r === "gone") gone.push(j.sub_id);
        }));
      }
      await rpc("dp_push_done", { p_done: done, p_gone: gone });
    }
    return new Response(null, { status: 204 });
  } catch (e) {
    console.error(e);
    return new Response(null, { status: 500 });
  }
});
