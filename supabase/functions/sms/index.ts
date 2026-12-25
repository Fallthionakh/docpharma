// DOCPHARMA : envoie les SMS en attente (016_sms_automatique.sql) par l'API Orange SMS Senegal. Déployée sous le nom
// « dp-sms », sans vérification de jeton : appelée par la base, elle ne prend aucun paramètre et ne renvoie aucune donnée.
// L'appeler sans raison ne fait que vider une file déjà prête.
// Secrets à créer dans Supabase : ORANGE_CLIENT_ID et ORANGE_CLIENT_SECRET.
import { createClient } from "npm:@supabase/supabase-js@2.49.4";

const ORANGE = "https://api.orange.com";
const FROM = "tel:+2210000"; // numéro d'envoi d'Orange pour le Sénégal
const SENDER = "DOCPHARMA"; // nom validé par Orange, 11 caractères au plus
const INFO = "763292000"; // même numéro que SMS_INFO dans index.html

export type Job = { id: number; kind: string; tel: string; nom: string; org: string; day: string; heure: string; inv: boolean };

// Sans accents ni signe hors alphabet SMS : un seul suffit à faire tomber la limite de 160 à 70 caractères
const plain = (t: string) =>
  t.replace(/œ/g, "oe").replace(/Œ/g, "OE").replace(/[’‘]/g, "'").normalize("NFD").replace(/[\u0300-\u036f]/g, "").replace(/[^\n\x20-\x5a\x61-\x7a]/g, " ");

// Mêmes formules que smsText dans index.html : la plus complète qui tient en un SMS. L'invitation saute si elle n'y tient pas.
export function text(j: Job) {
  const [y, m, d] = j.day.split("-");
  const wd = new Date(j.day + "T12:00:00Z").toLocaleDateString("fr-FR", { weekday: "long", timeZone: "UTC" }) + " ";
  const mk = (w: string, info: string, inv = "") => {
    const dt = `${w}${d}/${m}/${y}${j.heure ? " a " + j.heure : ""}`;
    const what = j.kind === "annule" ? `RDV du ${dt} annule` : `${{ modifie: "RDV deplace au", rappel: "rappel RDV" }[j.kind] ?? "RDV"} ${dt}`;
    return plain(`DOCPHARMA: ${j.nom}, ${what}${j.org ? ", " + j.org : ""}. ${info} ${INFO}.${inv} MERCI POUR VOTRE CONFIANCE`);
  };
  const L = "Pour toute info, contactez-nous au", S = "Infos:";
  const A = " Pour suivre vos RDV, demandez votre acces DOCPHARMA en pharmacie.", C = " Acces DOCPHARMA: voir votre pharmacie.";
  const V = [mk(wd, L), mk(wd, S), mk("", S)];
  if (j.inv && j.kind === "fixe") V.unshift(mk(wd, L, A), mk(wd, L, C), mk(wd, S, A), mk(wd, S, C), mk("", S, C));
  return V.find((t) => t.length <= 160) ?? V[V.length - 1];
}

async function token() {
  const id = Deno.env.get("ORANGE_CLIENT_ID"), secret = Deno.env.get("ORANGE_CLIENT_SECRET");
  if (!id || !secret) throw new Error("Clés Orange absentes des secrets");
  const r = await fetch(`${ORANGE}/oauth/v3/token`, {
    method: "POST",
    headers: { Authorization: "Basic " + btoa(`${id.trim()}:${secret.trim()}`), "Content-Type": "application/x-www-form-urlencoded", Accept: "application/json" },
    body: "grant_type=client_credentials",
    signal: AbortSignal.timeout(15000),
  });
  if (!r.ok) throw new Error(`Connexion à Orange refusée : ${r.status}`);
  return (await r.json()).access_token as string;
}

async function send(j: Job, bearer: string): Promise<[status: string, error: string]> {
  let r: Response;
  try {
    r = await fetch(`${ORANGE}/smsmessaging/v1/outbound/${encodeURIComponent(FROM)}/requests`, {
      method: "POST",
      headers: { Authorization: `Bearer ${bearer}`, "Content-Type": "application/json", Accept: "application/json" },
      body: JSON.stringify({ outboundSMSMessageRequest: {
        address: `tel:+${j.tel}`, senderAddress: FROM, senderName: SENDER, outboundSMSTextMessage: { message: text(j) } } }),
      signal: AbortSignal.timeout(15000),
    });
  } catch {
    return ["incertain", "sans réponse"];
  }
  await r.body?.cancel(); // la réponse reprend le numéro et le texte : on ne la garde ni ne l'écrit dans les journaux
  if (r.ok) return ["envoye", ""];
  console.warn("SMS refusé par Orange", r.status);
  if (r.status === 401 || r.status === 429) return ["attente", `Orange ${r.status}`];
  return [r.status >= 500 ? "incertain" : "echec", `Orange ${r.status}`];
}

if (import.meta.main) Deno.serve(async (req) => {
  if (req.method !== "POST") return new Response(null, { status: 405 });
  const admin = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
  const rpc = async (name: string, args = {}) => {
    const { data, error } = await admin.rpc(name, args);
    if (error) throw new Error(`${name} : ${error.message}`);
    return data;
  };
  try {
    const bearer = await token(); // avant de prendre un lot : sans connexion à Orange, la file attend
    const jobs: Job[] = await rpc("dp_sms_claim");
    for (const j of jobs) {
      const [p_status, p_error] = await send(j, bearer);
      await rpc("dp_sms_done", { p_id: j.id, p_status, p_error });
      await new Promise((ok) => setTimeout(ok, 250)); // Orange accepte 5 SMS par seconde
    }
    return new Response(null, { status: 204 });
  } catch (e) {
    console.error((e as Error).message);
    return new Response(null, { status: 500 });
  }
});
