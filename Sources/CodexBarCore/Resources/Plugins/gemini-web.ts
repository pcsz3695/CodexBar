defineProvider({
  id: "gemini",
  name: "Gemini app",
  endpoints: ["https://gemini.google.com"],
  settings: [],
  capabilities: ["browser-cookies", "http-status"],
  cookieDomains: ["gemini.google.com", "google.com"],
  cookiePolicy: { selection: "request-url", cache: "validated-single-entry", imports: "access-gated" },
  async fetchUsage(ctx) {
    const domain = "gemini.google.com";
    const availability = ctx.browser.availability(domain);
    if (availability === "off") throw ctx.fail.missingCredential("Gemini app cookies are disabled.");
    // UsagePageQuery from the public UsagePageSurface bundle; this is separate from Gemini CLI quotas.
    const signature = "2/dWbCvkVB0X16r9NPnxifeOAAqdCqMf0xeWvau9yPy7g=";
    const variables = JSON.stringify({
      g1Request: { entrypoints: ["GEMINI_USAGE_SETTINGS_UPGRADE_BANNER"] },
      workspaceRequest: { recommendationsForSurfaceRequests: [] },
    });
    const queryURL = (authuser?: number): string =>
      `https://${domain}/_/BardChatUi/graphql/schemas/GEMINI_WEB_GRAPHQL/executeQuery?` +
      (authuser !== undefined && authuser > 0 ? `authuser=${authuser}&` : "") +
      `query_signature=${encodeURIComponent(signature)}&variables=${encodeURIComponent(variables)}`;
    const invalid = (): never => {
      throw ctx.fail.parseFailure("Gemini app usage response changed. Update CodexBar or report this.");
    };
    const object = (value: unknown): Record<string, unknown> | undefined =>
      value !== null && typeof value === "object" && !Array.isArray(value)
        ? (value as Record<string, unknown>)
        : undefined;
    const resolveTier = (raw: unknown): string | undefined => {
      if (typeof raw !== "string") return undefined;
      const tier = raw.trim().toUpperCase();
      if (tier === "TIER1" || tier === "PRO" || tier === "AI_PRO" || tier.endsWith("_AI_PRO")) return "Pro";
      if (tier === "TIER2" || tier === "ULTRA" || tier === "AI_ULTRA" || tier.endsWith("_AI_ULTRA")) return "Ultra";
      if (tier === "PLUS" || tier === "AI_PLUS" || tier.endsWith("_AI_PLUS")) return "Plus";
      if (tier === "WORKSPACE" || tier === "BUSINESS" || tier === "ENTERPRISE" || tier === "STANDARD")
        return "Workspace";
      if (tier === "FREE" || tier === "TIER0") return "Free";
      return undefined;
    };
    const parseWindow = (pools: unknown[], type: string, minutes: number): CodexBarRateWindow | undefined => {
      const pool = pools.map(object).find((entry) => entry !== undefined && entry.poolType === type);
      const percent = pool !== undefined ? pool.percentageUsed : undefined;
      if (typeof percent !== "number" || !Number.isFinite(percent) || percent < 0) return undefined;
      const gxu = pool !== undefined ? object(pool.gxu) : undefined;
      const rawReset = gxu !== undefined ? gxu.windowRefreshesAt : undefined;
      let resetsAt: Date | undefined;
      if (typeof rawReset === "string" && /^\d{4}-\d{2}-\d{2}T/.test(rawReset)) {
        try {
          const date = ctx.date.iso(rawReset);
          if (Number.isFinite(date.getTime())) resetsAt = date;
        } catch (error) {
          void error;
        }
      }
      return { usedPercent: Math.min(100, percent * 100), windowMinutes: minutes, resetsAt };
    };

    const cachedSlot = ctx.cache.get<number>("preferred_authuser");
    let rejected = false;
    let sawAccountWithoutWindows = false;

    for await (const session of ctx.browser.sessions(domain)) {
      const preferSecondary =
        session.cachedAt !== undefined &&
        typeof cachedSlot === "number" &&
        Number.isSafeInteger(cachedSlot) &&
        cachedSlot > 0 &&
        cachedSlot <= 3;
      const slots: Array<number | undefined> = preferSecondary
        ? [cachedSlot, undefined, ...[1, 2].filter((slot) => slot !== cachedSlot)]
        : [undefined, 1, 2];

      let sessionSignedIn = false;
      for (let index = 0; index < slots.length; index += 1) {
        const slot = slots[index];
        const referer = slot !== undefined && slot > 0 ? `https://${domain}/u/${slot}/usage` : `https://${domain}/usage`;
        const response = await ctx.http.get(queryURL(slot), {
          cookieSession: session.id,
          headers: { Accept: "application/json", Referer: referer },
          timeoutSeconds: 8,
          retryPolicy: "transientIdempotent",
        });
        const signedOut =
          (response.status >= 300 && response.status < 400) ||
          response.status === 401 ||
          response.status === 403 ||
          (response.status === 200 && response.bodyText.trimStart().startsWith("<"));
        if (signedOut) {
          if (slot === undefined && !sessionSignedIn) {
            ctx.browser.rejectCookie(domain, session);
            rejected = true;
            break;
          }
          if (preferSecondary && index === 0) continue;
          break;
        }
        if (response.status === 400 && slot !== undefined) {
          if (preferSecondary && index === 0) continue;
          break;
        }
        if (response.status === 429) throw ctx.fail.rateLimited("Gemini app usage is rate limited.");
        if (response.status >= 500) throw ctx.fail.providerUnavailable("Gemini app usage is temporarily unavailable.");
        if (response.status !== 200) throw ctx.fail.apiFailure(`Gemini app returned HTTP ${response.status}.`);

        let results: unknown;
        try {
          results = JSON.parse(response.bodyText.trim().replace(/^\)\]\}'\s*/, ""));
        } catch (error) {
          void error;
          return invalid();
        }
        if (!Array.isArray(results)) return invalid();
        const data = results
          .map((entry) => {
            const item = object(entry);
            return item !== undefined ? object(item.data) : undefined;
          })
          .filter((value): value is Record<string, unknown> => value !== undefined);
        if (data.length === 0) return invalid();
        const result = data.find((value) => Object.prototype.hasOwnProperty.call(value, "viewer"));
        if (!result) return invalid();
        if (result.viewer === null) {
          if (slot === undefined && !sessionSignedIn) {
            ctx.browser.rejectCookie(domain, session);
            rejected = true;
            break;
          }
          if (preferSecondary && index === 0) continue;
          break;
        }

        sessionSignedIn = true;
        const viewer = object(result.viewer);
        if (!viewer) return invalid();
        const rpcs = object(viewer.rpcs);
        const usage = rpcs !== undefined ? object(rpcs.getUsageInfo) : undefined;
        if (!usage || !Array.isArray(usage.pools)) return invalid();

        const primary = parseWindow(usage.pools, "GXU_FIVE_HOURLY", 300);
        const secondary = parseWindow(usage.pools, "GXU_WEEKLY", 10080);
        if (!primary && !secondary) {
          sawAccountWithoutWindows = true;
          continue;
        }

        ctx.cache.set("preferred_authuser", slot !== undefined ? slot : 0, 21600);
        if (availability !== "manual") ctx.browser.acceptCookie(domain, session);
        const email = typeof viewer.email === "string" && viewer.email.trim() ? viewer.email.trim() : undefined;
        return {
          primary,
          secondary,
          identity: {
            email,
            loginMethod: resolveTier(usage.subscriptionTier),
          },
          dataConfidence: "exact",
        };
      }

      if (sessionSignedIn && session.cachedAt !== undefined) {
        // Evict a cached session whose account lost Gemini app quota windows so fresh profiles are checked.
        ctx.browser.rejectCookie(domain, session);
      }
    }

    if (sawAccountWithoutWindows) {
      throw ctx.fail.providerUnavailable("This Google account reports no Gemini app usage windows.");
    }
    if (rejected) throw ctx.fail.authenticationExpired("Sign in again at gemini.google.com/usage.");
    throw ctx.fail.missingCredential(
      `Sign in at gemini.google.com/usage. Supported browsers: ${ctx.browser.supportedBrowsers}. Or paste its Cookie header.`,
    );
  },
});
