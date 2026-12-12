using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Text.Json;

sealed class QuizAiEngine(HttpClient quotaClient, string supabaseUrl, string? secretKey)
{
    private sealed record Model(string Provider, string Id, string? Key);

    private readonly Model[] models = BuildModels();
    private readonly bool smartQuotaEnabled =
        string.Equals(Environment.GetEnvironmentVariable("RYZO_SMART_QUOTA_ENABLED"), "true",
            StringComparison.OrdinalIgnoreCase);

    private static Model[] BuildModels()
    {
        var groq = Environment.GetEnvironmentVariable("GROQ_API_KEY");
        var google = Environment.GetEnvironmentVariable("GOOGLE_AI_API_KEY");
        return
        [
            new("groq", "openai/gpt-oss-20b", groq),
            new("google", "gemini-3.5-flash-lite", google),
            new("google", "gemma-4-26b-a4b-it", google),
            new("groq", "qwen/qwen3.8-27b", groq),
            new("google", "gemini-3.8-flash", google),
            new("google", "gemma-4-31b-it", google),
            new("google", "gemini-4-hydrogen", google)
        ];
    }

    public bool HasCredentials => models.Any(model => !string.IsNullOrWhiteSpace(model.Key));

    public async Task<Item[]> GenerateAsync(HttpClient client, Guid userId, string systemPrompt,
        string userPrompt, int maxCompletion, int estimatedTokens, Func<string, Item[]> validate,
        Action<string, double> report, CancellationToken ct)
    {
        bool canShrink = false;
        bool canWait = false;
        bool limited = false;
        bool noSupportedQuestions = false;
        var cooledProviders = new HashSet<string>();
        foreach (var model in models)
        {
            if (!smartQuotaEnabled && model.Id is not ("openai/gpt-oss-20b" or "gemini-3.5-flash-lite" or "gemini-4-hydrogen"))
                continue;
            if (string.IsNullOrWhiteSpace(model.Key) || cooledProviders.Contains(model.Provider)) continue;

            var reservationId = Guid.NewGuid();
            string decision;
            try
            {
                decision = smartQuotaEnabled
                    ? await RpcAsync<string>("ryzo_ai_reserve205", new
                {
                    p_user_id = userId, p_provider = model.Provider, p_model = model.Id,
                    p_tokens = estimatedTokens, p_reservation_id = reservationId
                }, ct) ?? "unavailable"
                    : await RpcAsync<string>("ryzo_ai_attempt204",
                        new { p_user_id = userId, p_tokens = estimatedTokens }, ct) ?? "unavailable";
            }
            catch (Exception ex) when (!ct.IsCancellationRequested &&
                ex is HttpRequestException or OperationCanceledException or JsonException or IOException)
            {
                throw new AiBudgetException(503, "AI quota service is unavailable. Try later.");
            }

            switch (decision)
            {
                case "ok": break;
                case "disabled": continue;
                case "minute":
                case "provider_tokens":
                    canWait = true;
                    goto case "too_large";
                case "too_large":
                case "user":
                    canShrink = true;
                    limited = true;
                    continue;
                case "cooldown":
                case "provider_minute":
                    canWait = true;
                    goto case "provider_day";
                case "provider_day":
                    limited = true;
                    continue;
                case "day": throw new AiBudgetException(429, "RYZO's rolling 24-hour AI allowance is full.");
                case "paused": throw new AiBudgetException(503, "AI generation is paused.");
                default: throw new AiBudgetException(503, "AI quota service is unavailable. Try later.");
            }

            int? actualTokens = null;
            int cooldownSeconds = 0;
            try
            {
                using var msg = BuildRequest(model, systemPrompt, userPrompt, maxCompletion);
                using var timeout = CancellationTokenSource.CreateLinkedTokenSource(ct);
                timeout.CancelAfter(TimeSpan.FromSeconds(25));
                using var response = await client.SendAsync(msg, timeout.Token);
                if (!response.IsSuccessStatusCode)
                {
                    int status = (int)response.StatusCode;
                    if (status == 429 || status is 500 or 502 or 503 or 504)
                    {
                        limited |= status == 429;
                        // A provider-wide quota error is different from a temporary model failure.
                        // Preserve the legacy path while allowing smart-mode model failover on 5xx.
                        if (status == 429 || !smartQuotaEnabled)
                        {
                            cooldownSeconds = CooldownSeconds(response, status == 429 ? 60 : 15);
                            canWait |= status == 429 && cooldownSeconds <= 60;
                            cooledProviders.Add(model.Provider);
                        }
                    }
                    Console.WriteLine($"Quiz model {model.Id} returned HTTP {status}.");
                    report("Trying another quiz model", 0);
                    continue;
                }

                using var doc = JsonDocument.Parse(await response.Content.ReadAsStringAsync(timeout.Token));
                var root = doc.RootElement;
                bool groq = model.Provider == "groq";
                actualTokens = ReadUsage(root, groq);
                string? content = groq
                    ? root.GetProperty("choices")[0].GetProperty("message").GetProperty("content").GetString()
                    : string.Concat(root.GetProperty("candidates")[0].GetProperty("content").GetProperty("parts")
                        .EnumerateArray().Where(part => !part.TryGetProperty("thought", out var thought)
                            || thought.ValueKind != JsonValueKind.True)
                        .Select(part => part.TryGetProperty("text", out var value) ? value.GetString() : ""));
                var items = validate(content ?? "");
                if (items.Length > 0) return items;
                noSupportedQuestions = true;
                report("Trying another quiz model", 0);
            }
            catch (Exception ex) when (!ct.IsCancellationRequested &&
                ex is HttpRequestException or IOException or OperationCanceledException or JsonException
                    or KeyNotFoundException or InvalidOperationException or IndexOutOfRangeException)
            {
                if (ex is HttpRequestException or IOException or OperationCanceledException)
                {
                    cooldownSeconds = 15;
                    cooledProviders.Add(model.Provider);
                }
                Console.WriteLine($"Quiz model {model.Id} failed ({ex.GetType().Name}).");
                report("Trying another quiz model", 0);
            }
            finally
            {
                if (smartQuotaEnabled && (actualTokens.HasValue || cooldownSeconds > 0))
                    await FinishAsync(reservationId, actualTokens, cooldownSeconds);
            }
        }

        if (limited) throw new AiBudgetException(429,
            "AI quota is busy or exhausted. Try again later.", canShrink, canWait);
        if (noSupportedQuestions) return [];
        throw new AiBudgetException(503, "No verified free quiz model is currently available.");
    }

    private HttpRequestMessage BuildRequest(Model model, string system, string prompt, int maxCompletion)
    {
        if (model.Provider == "groq")
        {
            var request = new HttpRequestMessage(HttpMethod.Post, "https://api.groq.com/openai/v1/chat/completions");
            request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", model.Key);
            var body = new Dictionary<string, object>
            {
                ["model"] = model.Id, ["temperature"] = 0.3, ["max_completion_tokens"] = maxCompletion,
                ["response_format"] = new { type = "json_object" },
                ["messages"] = new[] { new { role = "system", content = system }, new { role = "user", content = prompt } }
            };
            if (smartQuotaEnabled && model.Id == "openai/gpt-oss-20b") body["reasoning_effort"] = "low";
            request.Content = JsonContent.Create(body);
            return request;
        }

        var google = new HttpRequestMessage(HttpMethod.Post,
            $"https://generativelanguage.googleapis.com/v1beta/models/{model.Id}:generateContent");
        google.Headers.Add("x-goog-api-key", model.Key);
        google.Content = JsonContent.Create(new
        {
            contents = new[] { new { role = "user", parts = new[] { new { text = system + "\n\n" + prompt } } } },
            generationConfig = GoogleConfig(model.Id, maxCompletion)
        });
        return google;
    }

    private Dictionary<string, object> GoogleConfig(string id, int maxCompletion)
    {
        var config = new Dictionary<string, object>
        {
            ["temperature"] = 0.3,
            ["maxOutputTokens"] = maxCompletion
        };
        bool gemma = id.StartsWith("gemma-", StringComparison.Ordinal);
        if (!gemma) config["responseMimeType"] = "application/json";
        if (!smartQuotaEnabled) return config;
        if (!gemma)
        {
            config["thinkingConfig"] = new { thinkingLevel = id == "gemini-3.5-flash-lite" ? "MINIMAL" : "LOW" };
            config["responseJsonSchema"] = JsonSerializer.Deserialize<JsonElement>("""
                {"type":"object","properties":{"questions":{"type":"array","items":{"type":"object","properties":{"question":{"type":"string"},"difficulty":{"type":"string","enum":["Easy","Medium","Hard"]},"answers":{"type":"array","items":{"type":"string"}},"correct":{"type":"integer"},"explanation":{"type":"string"},"sourcePage":{"type":"integer"},"evidence":{"type":"string"}},"required":["question","difficulty","answers","correct","explanation","sourcePage","evidence"]}}},"required":["questions"]}
                """);
        }
        return config;
    }

    private static int? ReadUsage(JsonElement root, bool groq)
    {
        if (root.ValueKind == JsonValueKind.Object &&
            root.TryGetProperty(groq ? "usage" : "usageMetadata", out var usage) &&
            usage.ValueKind == JsonValueKind.Object &&
            usage.TryGetProperty(groq ? "total_tokens" : "totalTokenCount", out var total) &&
            total.ValueKind == JsonValueKind.Number && total.TryGetInt32(out var tokens) && tokens > 0)
            return tokens;
        return null;
    }

    private static int CooldownSeconds(HttpResponseMessage response, int fallback)
    {
        var retry = response.Headers.RetryAfter;
        double? seconds = retry?.Delta?.TotalSeconds ??
            (retry?.Date - DateTimeOffset.UtcNow)?.TotalSeconds;
        return (int)Math.Clamp(Math.Ceiling(seconds ?? fallback), 1, 86400);
    }

    private async Task<T?> RpcAsync<T>(string name, object arguments, CancellationToken ct)
    {
        using var msg = new HttpRequestMessage(HttpMethod.Post, supabaseUrl + "/rest/v1/rpc/" + name);
        msg.Headers.Add("apikey", secretKey!);
        msg.Content = JsonContent.Create(arguments);
        using var response = await quotaClient.SendAsync(msg, ct);
        response.EnsureSuccessStatusCode();
        if (response.StatusCode == System.Net.HttpStatusCode.NoContent) return default;
        return await response.Content.ReadFromJsonAsync<T>(cancellationToken: ct);
    }

    private async Task FinishAsync(Guid reservationId, int? actualTokens, int cooldownSeconds)
    {
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(3));
        try
        {
            await RpcAsync<JsonElement>("ryzo_ai_finish205", new
            {
                p_reservation_id = reservationId, p_actual_tokens = actualTokens,
                p_cooldown_seconds = cooldownSeconds
            }, timeout.Token);
        }
        catch (Exception ex) when (ex is HttpRequestException or OperationCanceledException or JsonException or IOException)
        {
            Console.WriteLine($"AI reservation settlement unavailable ({ex.GetType().Name}).");
        }
    }
}
