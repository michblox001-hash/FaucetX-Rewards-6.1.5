import { createClient } from "npm:@supabase/supabase-js@2.57.4";
import { hasValidCronAuthorization } from "./authorization.ts";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Access-Control-Allow-Headers": "Content-Type, Authorization, Apikey",
};

const supabaseUrl = Deno.env.get("SUPABASE_URL")!;
const supabaseServiceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const botToken = Deno.env.get("TELEGRAM_BOT_TOKEN")!;
const replyKeyboard = {
  keyboard: [["💰 Balance", "👥 Referral"]],
  resize_keyboard: true,
  is_persistent: true,
};

const supabase = createClient(supabaseUrl, supabaseServiceKey, {
  auth: { autoRefreshToken: false, persistSession: false },
});

function formatFCX(amount: number | string): string {
  return new Intl.NumberFormat("en-US", {
    minimumFractionDigits: 2,
    maximumFractionDigits: 4,
  }).format(Number(amount));
}

async function sendMessage(chatId: number | string, text: string): Promise<boolean> {
  if (!botToken) return false;
  try {
    const res = await fetch(`https://api.telegram.org/bot${botToken}/sendMessage`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ chat_id: chatId, text, parse_mode: "HTML", reply_markup: replyKeyboard }),
    });
    const json = await res.json();
    return json.ok === true;
  } catch {
    return false;
  }
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") {
    return new Response(null, { status: 200, headers: corsHeaders });
  }
  if (req.method !== "POST") {
    return new Response(JSON.stringify({ error: "Method not allowed" }), {
      status: 405,
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  }
  if (!Deno.env.get("CRON_SECRET")) {
    return new Response(JSON.stringify({ error: "Notification worker is not configured" }), {
      status: 503,
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  }
  if (!hasValidCronAuthorization(
    req.headers.get("Authorization"),
    Deno.env.get("CRON_SECRET"),
  )) {
    return new Response(JSON.stringify({ error: "Unauthorized" }), {
      status: 401,
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  }

  try {
    // Find active sessions that have ended and haven't been notified yet
    const { data: sessions, error } = await supabase
      .from("mining_sessions")
      .select("id, user_id, total_reward, ends_at, profiles!inner(telegram_id, first_name)")
      .eq("status", "active")
      .eq("bot_notified", false)
      .lt("ends_at", new Date().toISOString())
      .limit(50);

    if (error) throw error;

    const results: { session_id: string; notified: boolean }[] = [];

    for (const session of sessions ?? []) {
      const profile = (session as any).profiles;
      const telegramId = profile?.telegram_id;
      const firstName = profile?.first_name ?? "there";
      const rewardFCX = formatFCX(session.total_reward as number);

      if (!telegramId) {
        results.push({ session_id: session.id, notified: false });
        continue;
      }

      const text =
        `⛏️ <b>Mining Complete, ${firstName}!</b>\n\n` +
        `Your session has finished and <b>${rewardFCX} FCX</b> is waiting for you.\n\n` +
        `🚀 Open FaucetX to claim your coins!`;

      const notified = await sendMessage(telegramId, text);

      // Keep failed deliveries retryable on the next scheduled invocation.
      if (notified) {
        await supabase
          .from("mining_sessions")
          .update({ bot_notified: true })
          .eq("id", session.id);
      }

      results.push({ session_id: session.id, notified });
    }

    return new Response(
      JSON.stringify({ processed: results.length, results }),
      { headers: { ...corsHeaders, "Content-Type": "application/json" } }
    );
  } catch (err: any) {
    return new Response(
      JSON.stringify({ error: err.message ?? "Internal server error" }),
      { status: 500, headers: { ...corsHeaders, "Content-Type": "application/json" } }
    );
  }
});
