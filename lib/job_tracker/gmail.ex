defmodule JobTracker.Gmail do
  @moduledoc """
  Gmail API (read-only) for the signed-in Google user.

  Requires `users.gmail_refresh_token` (from Google OAuth with the
  `gmail.readonly` scope). Access tokens are refreshed automatically when
  expired and persisted via `JobTracker.Accounts.persist_gmail_token_refresh/3`.
  """

  alias JobTracker.Accounts
  alias JobTracker.Users.User

  require Logger

  # NOTE: We intentionally do NOT apply a strict Gmail query filter here.
  # We fetch broadly from INBOX and SENT, then filter job-related content in `JobTracker.EmailParser`.
  @inbox_query ""
  @sent_query ""

  @list_page_size 500

  # TEMPORARY: stop list pagination early (per label) — do not accumulate 47k+ ids in memory.
  @list_id_max 500

  # TEMPORARY: limit metadata detail fetches so the sync pipeline can complete while debugging.
  @detail_fetch_max 500

  @doc """
  Fetches message summaries broadly from `INBOX` and `SENT`.

  Uses Gmail `users.messages.list` pagination (`nextPageToken`) until there are **no more pages**
  or the **temporary id cap** (500 unique ids per label) is reached, then loads metadata for each id.

  **Temporary (debug):** `users.messages.list` pagination stops after **500 unique ids per
  label** (INBOX and SENT each). `users.messages.get` detail fetches are also capped (see
  `@detail_fetch_max`) so the VM is not overloaded while debugging.

  ## Example success shape

      {:ok,
       %{
         query: "INBOX and SENT (no q filter)",
         max_results: 500,
         result_size_estimate: 42,
         messages: [
           %{
             id: "18abc...",
             thread_id: "18def...",
             subject: "Thank you for your application",
             snippet: "We received your application for...",
             from: "Acme Recruiting <jobs@acme.com>",
             label_ids: ["INBOX", "UNREAD"],
             internal_date_ms: "1710000000000"
           }
         ]
       }}

  """
  def fetch_emails(%User{} = user) do
    with {:ok, access_token} <- ensure_access_token(user),
         {:ok, inbox_body} <-
           list_all_message_refs(access_token, q: @inbox_query, label_ids: ["INBOX"]),
         {:ok, sent_body} <-
           list_all_message_refs(access_token, q: @sent_query, label_ids: ["SENT"]),
         {:ok, list_body} <- merge_list_bodies(inbox_body, sent_body) do
      ids_count = list_body |> Map.get("messages", []) |> length()
      Logger.info("[gmail] total ids used = #{ids_count}")

      {:ok, messages} = fetch_message_details(access_token, list_body)

      Logger.info("[gmail] details_fetched=#{length(messages)} (list ids=#{ids_count})")

      {:ok,
       %{
         query: "INBOX and SENT (no q filter)",
         max_results: :all,
         result_size_estimate: Map.get(list_body, "resultSizeEstimate"),
         messages: messages
       }}
    end
  end

  defp ensure_access_token(%User{gmail_refresh_token: nil}),
    do: {:error, :missing_gmail_refresh_token}

  defp ensure_access_token(%User{} = user) do
    if access_token_expired?(user) do
      refresh_access_token(user)
    else
      {:ok, user.gmail_access_token}
    end
  end

  defp access_token_expired?(%User{gmail_token_expires_at: nil}), do: true

  defp access_token_expired?(%User{gmail_token_expires_at: at}) do
    skewed = DateTime.add(at, -120, :second)
    DateTime.compare(DateTime.utc_now(), skewed) != :lt
  end

  defp refresh_access_token(%User{} = user) do
    with {:ok, body} <- post_oauth_refresh(user.gmail_refresh_token),
         %{"access_token" => access} <- body,
         {:ok, expires_at} <- expires_at_from_response(body),
         {:ok, _} <- Accounts.persist_gmail_token_refresh(user, access, expires_at) do
      {:ok, access}
    else
      %{} = body -> {:error, {:oauth_refresh, body}}
      {:error, _} = err -> err
      _ -> {:error, :oauth_refresh_unexpected}
    end
  end

  defp expires_at_from_response(%{"expires_in" => sec}) when is_integer(sec) do
    {:ok, DateTime.add(DateTime.utc_now(), sec, :second)}
  end

  defp expires_at_from_response(%{"expires_in" => sec}) when is_binary(sec) do
    {:ok, DateTime.add(DateTime.utc_now(), String.to_integer(sec), :second)}
  end

  defp expires_at_from_response(_), do: {:error, :missing_expires_in}

  defp post_oauth_refresh(refresh_token) do
    cfg = google_oauth_config()

    with {:ok, client_id} <- fetch_config(cfg, :client_id),
         {:ok, client_secret} <- fetch_config(cfg, :client_secret) do
      post_refresh_request(client_id, client_secret, refresh_token)
    end
  end

  defp google_oauth_config do
    Application.get_env(:ueberauth, Ueberauth.Strategy.Google.OAuth)
  end

  defp fetch_config(nil, _), do: {:error, :missing_google_oauth_config}

  defp fetch_config(cfg, key) do
    case Keyword.get(cfg, key) do
      nil -> {:error, :missing_google_oauth_config}
      "" -> {:error, :missing_google_oauth_config}
      val when is_binary(val) -> {:ok, val}
      val -> {:ok, to_string(val)}
    end
  end

  defp post_refresh_request(client_id, client_secret, refresh_token) do
    body =
      URI.encode_query(%{
        client_id: client_id,
        client_secret: client_secret,
        refresh_token: refresh_token,
        grant_type: "refresh_token"
      })

    client = Tesla.client([])

    case Tesla.post(client, "https://oauth2.googleapis.com/token", body,
           headers: [{"content-type", "application/x-www-form-urlencoded"}]
         ) do
      {:ok, %Tesla.Env{status: 200, body: body}} when is_binary(body) ->
        {:ok, Jason.decode!(body)}

      {:ok, %Tesla.Env{status: 200, body: %{} = body}} ->
        {:ok, body}

      {:ok, %Tesla.Env{status: status, body: body}} ->
        {:error, {:oauth_refresh_http, status, body}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp gmail_client(access_token) do
    Tesla.client([
      {Tesla.Middleware.BaseUrl, "https://gmail.googleapis.com"},
      {Tesla.Middleware.Headers, [{"authorization", "Bearer #{access_token}"}]},
      Tesla.Middleware.JSON
    ])
  end

  defp list_all_message_refs(access_token, opts) do
    q = Keyword.fetch!(opts, :q)
    label_ids = Keyword.get(opts, :label_ids, [])
    list_all_message_refs(access_token, q, label_ids, nil, [], MapSet.new(), nil, 1)
  end

  defp list_all_message_refs(
         access_token,
         q,
         label_ids,
         page_token,
         acc_refs,
         seen_ids,
         estimate,
         page_num
       ) do
    # Gmail allows at most 500 message ids per list request.
    max_results = @list_page_size

    case list_messages_page(access_token,
           q: q,
           label_ids: label_ids,
           max_results: max_results,
           page_token: page_token
         ) do
      {:ok, body} ->
        estimate = estimate || Map.get(body, "resultSizeEstimate")
        page_refs = Map.get(body, "messages") || []
        Logger.info("[gmail] page #{page_num} fetched #{length(page_refs)}")
        {acc_refs, seen_ids} = append_unique_refs(acc_refs, seen_ids, page_refs)
        acc_refs = Enum.take(acc_refs, @list_id_max)
        next_token = Map.get(body, "nextPageToken")

        cond do
          length(acc_refs) >= @list_id_max ->
            Logger.info("[gmail] early stop after #{@list_id_max} ids")
            {:ok, %{"messages" => acc_refs, "resultSizeEstimate" => estimate}}

          next_token in [nil, ""] ->
            {:ok, %{"messages" => acc_refs, "resultSizeEstimate" => estimate}}

          true ->
            list_all_message_refs(
              access_token,
              q,
              label_ids,
              next_token,
              acc_refs,
              seen_ids,
              estimate,
              page_num + 1
            )
        end

      {:error, _} = err ->
        err
    end
  end

  defp merge_list_bodies(a, b) when is_map(a) and is_map(b) do
    msgs =
      (Map.get(a, "messages") || []) ++ (Map.get(b, "messages") || [])

    {uniq, _seen} =
      Enum.reduce(msgs, {[], MapSet.new()}, fn ref, {acc, seen} ->
        id = ref_id(ref)

        cond do
          not is_binary(id) or id == "" -> {acc, seen}
          MapSet.member?(seen, id) -> {acc, seen}
          true -> {[ref | acc], MapSet.put(seen, id)}
        end
      end)

    {:ok,
     %{
       "messages" => Enum.reverse(uniq),
       "resultSizeEstimate" =>
         Map.get(a, "resultSizeEstimate") || Map.get(b, "resultSizeEstimate")
     }}
  end

  defp append_unique_refs(acc_refs, seen_ids, page_refs) do
    Enum.reduce(page_refs, {acc_refs, seen_ids}, fn ref, {acc, seen} ->
      id = ref_id(ref)

      cond do
        not is_binary(id) or id == "" ->
          {acc, seen}

        MapSet.member?(seen, id) ->
          {acc, seen}

        true ->
          {acc ++ [ref], MapSet.put(seen, id)}
      end
    end)
  end

  defp ref_id(%{"id" => id}), do: id
  defp ref_id(%{id: id}), do: id
  defp ref_id(_), do: nil

  defp list_messages_page(access_token, opts) do
    client = gmail_client(access_token)
    max_results = Keyword.fetch!(opts, :max_results)
    q = Keyword.fetch!(opts, :q)
    label_ids = Keyword.get(opts, :label_ids, [])

    query =
      [q: q, maxResults: max_results]
      |> maybe_put_label_ids(label_ids)
      |> maybe_put_page_token(Keyword.get(opts, :page_token))

    case Tesla.get(client, "/gmail/v1/users/me/messages", query: query) do
      {:ok, %Tesla.Env{status: 200, body: %{} = body}} ->
        {:ok, body}

      {:ok, %Tesla.Env{status: 200, body: body}} when is_binary(body) ->
        {:ok, Jason.decode!(body)}

      {:ok, %Tesla.Env{status: status, body: body}} ->
        {:error, {:gmail_list, status, body}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp maybe_put_page_token(query, nil), do: query
  defp maybe_put_page_token(query, ""), do: query

  defp maybe_put_page_token(query, token) when is_binary(token),
    do: Keyword.put(query, :pageToken, token)

  defp maybe_put_label_ids(query, []), do: query

  defp maybe_put_label_ids(query, label_ids) when is_list(label_ids) do
    Keyword.put(query, :labelIds, label_ids)
  end

  defp fetch_message_details(access_token, list_body) do
    ids =
      list_body
      |> Map.get("messages", [])
      |> Enum.map(& &1["id"])
      |> Enum.reject(&is_nil/1)
      |> Enum.take(@detail_fetch_max)

    Logger.info("🚀 starting detail fetch for #{length(ids)} messages")

    client = gmail_client(access_token)

    results =
      ids
      |> Task.async_stream(
        fn id -> fetch_one_message(client, id) end,
        max_concurrency: 16,
        ordered: true,
        timeout: 30_000,
        on_timeout: :kill_task
      )
      |> Enum.flat_map(fn
        {:ok, {:ok, msg}} ->
          [msg]

        {:ok, {:error, reason}} ->
          Logger.warning("[gmail] message get failed id batch item: #{inspect(reason)}")
          []

        {:exit, reason} ->
          Logger.warning("[gmail] message detail task exited: #{inspect(reason)}")
          []

        other ->
          Logger.warning("[gmail] message detail stream item: #{inspect(other)}")
          []
      end)

    Logger.info("🚀 fetched message details count=#{length(results)}")

    {:ok, results}
  end

  defp fetch_one_message(client, id) do
    query =
      URI.encode_query([
        {"format", "metadata"},
        {"metadataHeaders", "Subject"},
        {"metadataHeaders", "From"},
        {"metadataHeaders", "To"}
      ])

    case Tesla.get(client, "/gmail/v1/users/me/messages/#{id}?#{query}") do
      {:ok, %Tesla.Env{status: 200, body: %{} = body}} ->
        {:ok, normalize_message(body)}

      {:ok, %Tesla.Env{status: 200, body: body}} when is_binary(body) ->
        {:ok, normalize_message(Jason.decode!(body))}

      {:ok, %Tesla.Env{status: status, body: body}} ->
        {:error, {:gmail_get, id, status, body}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp normalize_message(body) do
    headers =
      body
      |> Map.get("payload", %{})
      |> Map.get("headers", [])
      |> List.wrap()
      |> Enum.reduce(%{}, fn
        %{"name" => n, "value" => v}, acc ->
          Map.put(acc, String.downcase(to_string(n)), v)

        _, acc ->
          acc
      end)

    %{
      id: body["id"],
      thread_id: body["threadId"],
      subject: Map.get(headers, "subject"),
      snippet: body["snippet"],
      from: Map.get(headers, "from"),
      to: Map.get(headers, "to"),
      label_ids: body["labelIds"] || [],
      internal_date_ms: body["internalDate"]
    }
  end

  @doc """
  Gmail message id from a normalized message map (`id` from the API).
  """
  def message_id(msg), do: Map.get(msg, :id) || Map.get(msg, "id")

  @doc """
  Gmail thread id from a normalized message map (`threadId` from the API).
  """
  def thread_id(msg), do: Map.get(msg, :thread_id) || Map.get(msg, "threadId")

  @doc """
  Groups normalized messages so each Gmail thread is one list entry.

  * Messages with a non-empty `thread_id` are grouped together.
  * Messages without `thread_id` appear as `thread_id: nil` with a single-message list
    (caller should treat like a solo thread for fallback matching).
  """
  def group_messages_by_thread(messages) when is_list(messages) do
    messages
    |> Enum.group_by(&thread_group_key/1)
    |> Enum.map(fn
      {{:thread, tid}, msgs} ->
        %{thread_id: tid, messages: msgs}

      {{:solo, _mid}, msgs} ->
        %{thread_id: nil, messages: msgs}
    end)
  end

  defp thread_group_key(m) do
    tid = thread_id(m)
    mid = message_id(m)

    if is_binary(tid) and tid != "" do
      {:thread, tid}
    else
      {:solo, mid}
    end
  end
end
