type CampaignType = "channel" | "group" | "bot";
type JsonRecord = Record<string, unknown>;

export function campaignBudgetMeetsMinimum(budget: number, minimum: number): boolean {
  return Number.isFinite(budget) && Number.isFinite(minimum) && minimum > 0 && budget >= minimum;
}

export const telegramAdvertiserSteps: Record<CampaignType, readonly string[]> = {
  channel: ["title", "description", "destination_url", "instructions", "retention_hours", "budget_usd", "cpc_usd", "daily_budget_usd", "countries", "devices", "expires_at", "verify_admin", "review"],
  group: ["title", "description", "destination_url", "group_chat_id", "instructions", "retention_hours", "budget_usd", "cpc_usd", "daily_budget_usd", "countries", "devices", "expires_at", "verify_admin", "review"],
  bot: ["title", "description", "destination_url", "instructions", "objective", "budget_usd", "cpc_usd", "daily_budget_usd", "countries", "devices", "expires_at", "review"],
};

const optionalSkipSteps: Record<string, string> = {
  r: "retention_hours",
  g: "countries",
  d: "devices",
  e: "expires_at",
  l: "daily_budget_usd",
};

export function telegramAdvertiserSkipCode(step: string): string | null {
  return Object.entries(optionalSkipSteps).find(([, candidate]) => candidate === step)?.[0] ?? null;
}

export function parseTelegramAdvertiserSkipCallback(value: string): {
  wizardId: string;
  version: number;
  step: string;
} | null {
  const parsed = parseTelegramAdvertiserCallback(value);
  if (!parsed || !("step" in parsed)) return null;
  return parsed;
}

export type TelegramAdvertiserCallback =
  | { wizardId: string; version: number; step: string }
  | { wizardId: string; version: number; action: "verify" | "submit" | "draft" | "back" | "cancel" | "resume" | "set_daily_budget" };

export function parseTelegramAdvertiserCallback(value: string): TelegramAdvertiserCallback | null {
  const match = /^adw:([0-9a-f-]{36}):([0-9]{1,12}):([rgdel]|verify|submit|draft|back|cancel|resume|setdaily)$/i.exec(value);
  if (!match) return null;
  const version = Number(match[2]);
  if (!Number.isSafeInteger(version)) return null;
  const code = match[3]!.toLowerCase();
  const step = optionalSkipSteps[code];
  if (step) return { wizardId: match[1]!, version, step };
  if (code === "setdaily") {
    return { wizardId: match[1]!, version, action: "set_daily_budget" };
  }
  if (["verify", "submit", "draft", "back", "cancel", "resume"].includes(code)) {
    return {
      wizardId: match[1]!,
      version,
      action: code as "verify" | "submit" | "draft" | "back" | "cancel" | "resume",
    };
  }
  return null;
}

export function skippedTelegramAdvertiserDraft(step: string, draft: JsonRecord): JsonRecord | null {
  if (step === "retention_hours") {
    return { ...draft, retention_required: false, retention_hours: null };
  }
  if (step === "countries") return { ...draft, countries: [] };
  if (step === "devices") return { ...draft, devices: [] };
  if (step === "expires_at") return { ...draft, expires_at: null };
  if (step === "daily_budget_usd") {
    return { ...draft, daily_budget_usd: null };
  }
  return null;
}

export function parseTelegramAdvertiserBotLink(value: string): {
  username: string;
  url: string;
} | null {
  try {
    const url = new URL(value.trim());
    const segments = url.pathname.split("/").filter(Boolean);
    if (
      url.protocol !== "https:" ||
      url.hostname.toLowerCase() !== "t.me" ||
      url.port ||
      url.username ||
      url.password ||
      url.hash ||
      segments.length !== 1 ||
      !/^[A-Za-z0-9_]{5,32}$/i.test(segments[0] ?? "") ||
      (url.search && !/^\?start=[A-Za-z0-9_-]{1,64}$/i.test(url.search))
    ) return null;
    const username = segments[0]!;
    return { username, url: `https://t.me/${username}${url.search}` };
  } catch {
    return null;
  }
}

export function nextTelegramAdvertiserStep(
  campaignType: CampaignType,
  currentStep: string,
): string {
  const list = telegramAdvertiserSteps[campaignType];
  const index = list.indexOf(currentStep);
  return list[Math.min(index + 1, list.length - 1)] ?? "review";
}

export function previousTelegramAdvertiserStep(
  campaignType: CampaignType,
  currentStep: string,
): string {
  const list = telegramAdvertiserSteps[campaignType];
  const index = list.indexOf(currentStep);
  return list[Math.max(0, index - 1)] ?? "title";
}

export function parseTelegramAdvertiserResponse(
  step: string,
  value: string,
  campaignType?: CampaignType,
): { key: string; value: unknown } | string {
  const input = value.trim();
  if (step === "title" || step === "description" || step === "instructions") {
    const min = step === "title" ? 3 : step === "description" ? 10 : 3;
    const max = step === "title" ? 80 : step === "description" ? 300 : 1000;
    return input.length >= min && input.length <= max
      ? { key: step, value: input }
      : `Please enter ${min}–${max} characters.`;
  }
  if (step === "destination_url") {
    if (campaignType === "bot") {
      const botLink = parseTelegramAdvertiserBotLink(input);
      return botLink
        ? { key: step, value: botLink.url }
        : "Only a Telegram Bot link is accepted, such as https://t.me/YourExampleBot. Channel, group, invite and other links cannot be used here.";
    }
    return /^https:\/\/t\.me\/[A-Za-z0-9_+/-]+(?:\?[A-Za-z0-9_=&%-]+)?$/i.test(input) ||
        /^@[A-Za-z0-9_]{5,32}$/.test(input)
      ? { key: step, value: input }
      : "Enter a valid https://t.me/ destination link.";
  }
  if (step === "group_chat_id") {
    return /^-?\d{5,20}$/.test(input) ? { key: step, value: input } : "Enter a numeric group or supergroup ID.";
  }
  if (step === "retention_hours") {
    const parsed = Number(input);
    return Number.isInteger(parsed) && parsed > 0
      ? { key: step, value: parsed }
      : "Enter a positive whole number of retention hours.";
  }
  if (step === "objective") {
    return input === "start_bot"
      ? { key: step, value: input }
      : "The only supported Bot campaign objective is start_bot.";
  }
  if (step === "budget_usd") {
    const parsed = Number(input);
    return Number.isFinite(parsed) && parsed > 0 ? { key: step, value: parsed } : "Enter a positive USD amount.";
  }
  if (step === "cpc_usd") {
    const parsed = Number(input);
    return Number.isFinite(parsed) && parsed >= 0.005 &&
        /^\d+(?:\.\d{1,5})?$/.test(input)
      ? { key: step, value: parsed }
      : "Enter a CPC of at least $0.00500 with no more than five decimal places.";
  }
  if (step === "daily_budget_usd") {
    if (["no limit", "no daily limit"].includes(input.toLowerCase())) {
      return { key: step, value: null };
    }
    const parsed = Number(input);
    return Number.isFinite(parsed) && parsed > 0 &&
        /^\d+(?:\.\d{1,8})?$/.test(input)
      ? { key: step, value: parsed }
      : "Enter a positive daily USD limit or choose No Daily Limit.";
  }
  if (step === "countries") {
    const countries = input.split(",").map((part) => part.trim().toUpperCase());
    return countries.length <= 250 && countries.every((part) => /^[A-Z]{2}$/.test(part))
      ? { key: "countries", value: [...new Set(countries)] }
      : "Enter comma-separated 2-letter country codes, for example US,GB.";
  }
  if (step === "devices") {
    const devices = input.toLowerCase().split(",").map((part) => part.trim());
    return devices.length <= 3 && devices.every((part) => ["mobile", "desktop", "tablet"].includes(part))
      ? { key: "devices", value: [...new Set(devices)] }
      : "Choose mobile, desktop and/or tablet, for example mobile,desktop.";
  }
  if (step === "expires_at") {
    if (!/^\d{4}-\d{2}-\d{2}$/.test(input)) return "Enter a date in YYYY-MM-DD format.";
    const date = new Date(`${input}T23:59:59.000Z`);
    return Number.isFinite(date.getTime()) &&
        date.toISOString().slice(0, 10) === input &&
        date.getTime() > Date.now()
      ? { key: "expires_at", value: date.toISOString() }
      : "The end date must be a valid future date.";
  }
  return "That response is not valid for this step.";
}
