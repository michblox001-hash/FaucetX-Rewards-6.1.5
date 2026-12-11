const PUBLIC_HTTPS_HOST = /^(?=.{1,253}$)(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$/;

export function parsePostAdUrl(value: string): string | null {
  try {
    const url = new URL(value.trim());
    if (
      url.protocol !== 'https:' ||
      url.port ||
      !PUBLIC_HTTPS_HOST.test(url.hostname) ||
      url.username ||
      url.password
    ) return null;
    return url.toString();
  } catch {
    return null;
  }
}

export function estimatePostAdViews(budgetUsd: number, rewardFcx: number, usdPerFcx: number) {
  if (
    !Number.isFinite(budgetUsd) ||
    !Number.isFinite(rewardFcx) ||
    !Number.isFinite(usdPerFcx) ||
    budgetUsd <= 0 ||
    rewardFcx <= 0 ||
    usdPerFcx <= 0
  ) return { maxViews: 0, rewardCostFcx: 0, estimatedCostUsd: 0 };
  const costPerViewUsd = Math.round(rewardFcx * usdPerFcx * 10_000) / 10_000;
  if (costPerViewUsd <= 0) return { maxViews: 0, rewardCostFcx: 0, estimatedCostUsd: 0 };
  const normalizedBudget = Math.round(budgetUsd * 10_000) / 10_000;
  const maxViews = Math.floor(normalizedBudget / costPerViewUsd);
  return {
    maxViews,
    rewardCostFcx: maxViews * rewardFcx,
    estimatedCostUsd: maxViews * costPerViewUsd,
  };
}
