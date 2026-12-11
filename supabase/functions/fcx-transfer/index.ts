import { createClient } from "npm:@supabase/supabase-js@2.57.4";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Methods": "GET, POST, PUT, DELETE, OPTIONS",
  "Access-Control-Allow-Headers": "Content-Type, Authorization, X-Client-Info, Apikey",
};

const supabaseUrl = Deno.env.get("SUPABASE_URL")!;
const supabaseServiceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;

const supabase = createClient(supabaseUrl, supabaseServiceKey, {
  auth: { autoRefreshToken: false, persistSession: false },
});

interface TransferRequest {
  sender_id: string;
  recipient_handle: string;
  amount: number;
  balance_type: "earned" | "promotional";
  note?: string;
  pin?: string;
  request_id?: string;
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") {
    return new Response(null, { status: 200, headers: corsHeaders });
  }

  try {
    // Authenticate via Authorization header
    const authHeader = req.headers.get("Authorization");
    if (!authHeader?.startsWith("Bearer ")) {
      return new Response(JSON.stringify({ error: "Unauthorized" }), {
        status: 401,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    const token = authHeader.slice(7);
    const { data: { user }, error: authError } = await supabase.auth.getUser(token);
    if (authError || !user) {
      return new Response(JSON.stringify({ error: "Invalid token" }), {
        status: 401,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    const { sender_id, recipient_handle, amount, balance_type, note, request_id } = await req.json() as TransferRequest;

    // Validate sender matches token
    if (user.id !== sender_id) {
      return new Response(JSON.stringify({ error: "Sender ID mismatch" }), {
        status: 403,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    // Validate amount
    if (!amount || amount <= 0 || !["earned", "promotional"].includes(balance_type)) {
      return new Response(JSON.stringify({ error: "Invalid amount" }), {
        status: 400,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    if (amount > 100000) {
      return new Response(JSON.stringify({ error: "Transfer limit exceeded (max 100,000 FCX)" }), {
        status: 400,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    const cleanRequestId = request_id?.trim() || crypto.randomUUID();
    if (!/^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(cleanRequestId)) {
      return new Response(JSON.stringify({ error: "Invalid request id" }), {
        status: 400,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    // Validate handle
    let handle = recipient_handle.trim().toLowerCase();
    if (handle.startsWith("$")) handle = handle.slice(1);

    if (!handle || handle.length < 3 || handle.length > 20) {
      return new Response(JSON.stringify({ error: "Invalid FaucetX Pay handle" }), {
        status: 400,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    // Check if handle is telegram_id (numeric)
    const isTelegramId = /^\d+$/.test(handle);

    // Atomic transfer using Supabase RPC or manual transaction
    // We use a server-side SQL function for atomicity
    const { data: result, error: transferError } = await supabase.rpc("fcx_transfer", {
      p_sender_id: sender_id,
      p_recipient_identifier: handle,
      p_is_telegram_id: isTelegramId,
      p_amount: amount,
      p_balance_type: balance_type,
      p_note: note || null,
      p_request_id: cleanRequestId,
    });

    if (transferError) {
      console.error("Transfer RPC error:", transferError);
      return new Response(JSON.stringify({ error: transferError.message }), {
        status: 400,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    if (!result || !result.success) {
      return new Response(JSON.stringify({ error: result?.error || "Transfer failed" }), {
        status: 400,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    // The transfer RPC writes both ledger rows atomically; this call only
    // broadcasts the committed result.
    await supabase.channel("fcx-pay").send({
      type: "broadcast",
      event: "payment_sent",
      payload: {
        user_id: sender_id,
        transaction_id: result.transaction_id,
        amount: -amount,
        balance_after: result.sender_balance_after,
        type: "transfer_out",
      },
    });

    return new Response(
      JSON.stringify({
        success: true,
        transaction_id: result.transaction_id,
        amount,
        recipient_handle: result.recipient_handle,
        recipient_name: result.recipient_name,
        sender_balance_after: result.sender_balance_after,
        fee: result.fee,
      }),
      { status: 200, headers: { ...corsHeaders, "Content-Type": "application/json" } },
    );
  } catch (err) {
    console.error("fcx-transfer error:", err);
    return new Response(
      JSON.stringify({ error: err instanceof Error ? err.message : "Internal server error" }),
      { status: 500, headers: { ...corsHeaders, "Content-Type": "application/json" } },
    );
  }
});
