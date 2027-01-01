defmodule AshBilling.Providers.Stripe do
  @moduledoc """
  Stripe implementation of `AshBilling.Provider`.

  Webhook verification defaults to platform events (no top-level `account`).
  `:stripe_account` binds a Connect account and also sets the outbound
  `Stripe-Account` header. `:expected_livemode` accepts a boolean; otherwise the
  mode is inferred from configured live/test API credentials. Connect requires
  a bound mode. Platform endpoints without mode information retain legacy
  unrestricted mode behavior; set the boolean explicitly in production.
  Snapshot events are supported; non-nil v2 `context` envelopes are rejected.
  """

  @behaviour AshBilling.Provider

  @default_base_url "https://api.stripe.com"
  @default_tolerance 300

  @impl true
  def create_customer(params, opts \\ []) do
    req = build_req(opts)
    form_params = to_form_params(params)

    case Req.post(req, url: "/v1/customers", form: form_params) do
      {:ok, %{status: 200, body: %{"id" => id}}} ->
        {:ok, id}

      {:ok, %{status: status, body: body}} ->
        {:error, %{status: status, error: extract_error(body)}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def create_checkout_session(params, opts \\ []) do
    req = build_req(opts)
    form_params = to_form_params(params)

    case Req.post(req, url: "/v1/checkout/sessions", form: form_params) do
      {:ok, %{status: 200, body: %{"id" => id, "url" => url}}} ->
        {:ok, %{id: id, url: url}}

      {:ok, %{status: status, body: body}} ->
        {:error, %{status: status, error: extract_error(body)}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def create_portal_session(params, opts \\ []) do
    req = build_req(opts)
    form_params = to_form_params(params)

    case Req.post(req, url: "/v1/billing_portal/sessions", form: form_params) do
      {:ok, %{status: 200, body: %{"url" => url}}} ->
        {:ok, %{url: url}}

      {:ok, %{status: status, body: body}} ->
        {:error, %{status: status, error: extract_error(body)}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def list_payment_methods(id, opts) do
    type = Keyword.get(opts, :type, :card)
    cursor = opts[:starting_after]

    with :ok <- valid_customer(id),
         true <- type in [:card, :us_bank_account] || {:error, :invalid_type},
         :ok <- if(is_nil(cursor), do: :ok, else: valid_method(cursor)) do
      req = build_req(opts)
      query = [type: Atom.to_string(type)]
      query = if cursor, do: Keyword.put(query, :starting_after, cursor), else: query

      with {:ok, default} <- invoice_default(req, id),
           {:ok, %{"data" => items, "has_more" => more}} when is_list(items) and is_boolean(more) <-
             method_response(
               Req.get(req, url: "/v1/customers/#{id}/payment_methods", params: query)
             ),
           true <- Enum.all?(items, &owned_method?(&1, id, Atom.to_string(type))) do
        {:ok, %{data: Enum.map(items, &masked_method(&1, default)), has_more: more}}
      else
        {:error, _} = error -> error
        _ -> {:error, :invalid_response}
      end
    end
  end

  @impl true
  def set_default_payment_method(id, method_id, opts) do
    with :ok <- valid_customer(id), :ok <- valid_method(method_id) do
      req = build_req(opts)

      with {:ok, %{"id" => ^method_id, "customer" => ^id, "type" => type}}
           when type in ["card", "us_bank_account"] <-
             method_response(Req.get(req, url: "/v1/payment_methods/#{method_id}")),
           {:ok, default} <- invoice_default(req, id) do
        if default == method_id do
          :ok
        else
          form = to_form_params(%{invoice_settings: %{default_payment_method: method_id}})

          case method_response(Req.post(req, url: "/v1/customers/#{id}", form: form)) do
            {:ok, %{"id" => ^id, "invoice_settings" => %{"default_payment_method" => ^method_id}}} ->
              :ok

            {:error, _} = error ->
              error

            _ ->
              {:error, :invalid_response}
          end
        end
      else
        {:error, _} = error -> error
        _ -> {:error, :payment_method_not_attached}
      end
    end
  end

  defp valid_customer(id) do
    if is_binary(id) and Regex.match?(~r/\Acus_[a-zA-Z0-9_]+\z/, id),
      do: :ok,
      else: {:error, :invalid_customer_id}
  end

  defp valid_method(id) do
    if is_binary(id) and Regex.match?(~r/\Apm_[a-zA-Z0-9_]+\z/, id),
      do: :ok,
      else: {:error, :invalid_payment_method_id}
  end

  defp invoice_default(req, id) do
    case method_response(Req.get(req, url: "/v1/customers/#{id}")) do
      {:ok, %{"id" => ^id, "invoice_settings" => %{"default_payment_method" => value}}}
      when is_nil(value) or is_binary(value) ->
        {:ok, value}

      {:error, _} = error ->
        error

      _ ->
        {:error, :invalid_response}
    end
  end

  defp owned_method?(%{"customer" => id, "id" => method, "type" => type} = item, id, type) do
    valid_method(method) == :ok and is_map(item[type]) and
      is_binary(item[type]["last4"]) and Regex.match?(~r/\A[0-9]{4}\z/, item[type]["last4"])
  end

  defp owned_method?(_, _, _), do: false

  defp masked_method(%{"id" => id, "type" => type} = item, default) do
    %{
      id: id,
      type: type,
      last4: item[type]["last4"],
      invoice_default?: id == default,
      verification: :unknown
    }
  end

  defp method_response({:ok, %{status: 200, body: body}}), do: {:ok, body}
  defp method_response({:ok, %{status: status}}), do: {:error, {:provider_error, status}}
  defp method_response({:error, _}), do: {:error, :provider_unavailable}

  @impl true
  def get_subscription(subscription_id, opts \\ []) do
    with {:ok, path} <- subscription_path(subscription_id) do
      req = build_req(opts)

      case Req.get(req, url: path) do
        {:ok, %{status: 200, body: body}} ->
          {:ok, body}

        {:ok, %{status: status, body: body}} ->
          {:error, %{status: status, error: extract_error(body)}}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @impl true
  def cancel_subscription(subscription_id, opts \\ []) do
    with {:ok, path} <- subscription_path(subscription_id) do
      req = build_req(opts)
      at_period_end? = Keyword.get(opts, :at_period_end, true)

      result =
        if at_period_end? do
          Req.post(req,
            url: path,
            form: [{"cancel_at_period_end", "true"}]
          )
        else
          Req.delete(req, url: path)
        end

      case result do
        {:ok, %{status: 200, body: body}} ->
          {:ok, body}

        {:ok, %{status: status, body: body}} ->
          {:error, %{status: status, error: extract_error(body)}}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @impl true
  def resume_subscription(subscription_id, opts \\ []) do
    with {:ok, path} <- subscription_path(subscription_id) do
      req = build_req(opts)

      case Req.post(req,
             url: path,
             form: [{"cancel_at_period_end", "false"}]
           ) do
        {:ok, %{status: 200, body: body}} ->
          {:ok, body}

        {:ok, %{status: status, body: body}} ->
          {:error, %{status: status, error: extract_error(body)}}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @impl true
  def swap_plan(subscription_id, new_price_id, opts \\ []) do
    with {:ok, path} <- subscription_path(subscription_id),
         :ok <- validate_quantity_option(opts),
         {:ok, item_id, quantity} <- resolve_subscription_item(subscription_id, opts) do
      req = build_req(opts)
      proration_behavior = Keyword.get(opts, :proration_behavior, "create_prorations")

      item_params = %{"id" => item_id, "price" => new_price_id, "quantity" => quantity}

      params =
        %{
          "items" => [item_params],
          "proration_behavior" => to_string(proration_behavior)
        }
        |> then(fn p ->
          if p_date = Keyword.get(opts, :proration_date),
            do: Map.put(p, "proration_date", p_date),
            else: p
        end)

      form_params = to_form_params(params)

      case Req.post(req, url: path, form: form_params) do
        {:ok, %{status: 200, body: body}} ->
          {:ok, body}

        {:ok, %{status: status, body: body}} ->
          {:error, %{status: status, error: extract_error(body)}}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @impl true
  def update_quantity(subscription_id, quantity, opts \\ []) do
    with {:ok, path} <- subscription_path(subscription_id),
         :ok <- validate_quantity_value(quantity),
         {:ok, item_id} <- resolve_quantity_item_id(subscription_id, opts) do
      req = build_req(opts)
      proration_behavior = Keyword.get(opts, :proration_behavior, "create_prorations")

      item_params = %{"id" => item_id, "quantity" => quantity}

      params =
        %{
          "items" => [item_params],
          "proration_behavior" => to_string(proration_behavior)
        }
        |> then(fn p ->
          if p_date = Keyword.get(opts, :proration_date),
            do: Map.put(p, "proration_date", p_date),
            else: p
        end)

      form_params = to_form_params(params)

      case Req.post(req, url: path, form: form_params) do
        {:ok, %{status: 200, body: body}} ->
          {:ok, body}

        {:ok, %{status: status, body: body}} ->
          {:error, %{status: status, error: extract_error(body)}}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp subscription_path(subscription_id) do
    with true <- is_binary(subscription_id),
         trimmed <- String.trim(subscription_id),
         true <- trimmed != "" do
      encoded = URI.encode(trimmed, &URI.char_unreserved?/1)
      {:ok, "/v1/subscriptions/#{encoded}"}
    else
      _ -> {:error, :invalid_subscription_id}
    end
  end

  defp validate_quantity_value(quantity) when is_integer(quantity) and quantity > 0, do: :ok
  defp validate_quantity_value(_), do: {:error, :invalid_quantity}

  defp resolve_quantity_item_id(subscription_id, opts) do
    item_id = Keyword.get(opts, :subscription_item_id)

    if is_binary(item_id) and item_id != "" do
      {:ok, item_id}
    else
      with {:ok, body} <- get_subscription(subscription_id, opts),
           {:ok, item} <- select_subscription_item(body, item_id) do
        case item do
          %{"id" => id} when is_binary(id) and id != "" -> {:ok, id}
          _ -> {:error, {:missing_subscription_item, body}}
        end
      end
    end
  end

  defp validate_quantity_option(opts) do
    case Keyword.fetch(opts, :quantity) do
      :error -> :ok
      {:ok, quantity} when is_integer(quantity) and quantity > 0 -> :ok
      _ -> {:error, :invalid_quantity}
    end
  end

  defp resolve_subscription_item(subscription_id, opts) do
    item_id = Keyword.get(opts, :subscription_item_id)

    # An explicit item AND quantity fully specify the mutation. Otherwise read
    # once, both to select the item and to preserve its existing quantity.
    if is_binary(item_id) and item_id != "" and Keyword.has_key?(opts, :quantity) do
      {:ok, item_id, Keyword.fetch!(opts, :quantity)}
    else
      with {:ok, body} <- get_subscription(subscription_id, opts),
           {:ok, item} <- select_subscription_item(body, item_id),
           quantity <- Keyword.get(opts, :quantity, item["quantity"]) do
        if is_integer(quantity) and quantity > 0,
          do: {:ok, item["id"], quantity},
          else: {:error, :missing_subscription_quantity}
      end
    end
  end

  @doc false
  def select_subscription_item(body, requested_id) do
    case body do
      %{"items" => %{"data" => items} = collection} when is_list(items) ->
        cond do
          collection["has_more"] == true ->
            {:error, :incomplete_subscription_items}

          requested_id not in [nil, ""] ->
            case Enum.find(items, &(is_map(&1) and &1["id"] == requested_id)) do
              %{"id" => id} = item when is_binary(id) and id != "" -> {:ok, item}
              _ -> {:error, {:missing_subscription_item, body}}
            end

          true ->
            case items do
              [%{"id" => id} = item] when is_binary(id) and id != "" -> {:ok, item}
              [] -> {:error, {:missing_subscription_item, body}}
              [_] -> {:error, {:missing_subscription_item, body}}
              _ -> {:error, :ambiguous_subscription_items}
            end
        end

      _ ->
        {:error, {:missing_subscription_item, body}}
    end
  end

  @impl true
  def verify_webhook(payload, signature_header, secret, opts \\ []) do
    tolerance = Keyword.get(opts, :tolerance, @default_tolerance)

    with :ok <- validate_secret(secret),
         {:ok, header} when is_binary(header) <- extract_signature_header(signature_header),
         {:ok, timestamp, signatures} <- parse_header(header),
         :ok <- verify_timestamp(timestamp, tolerance),
         :ok <- verify_signature(payload, timestamp, signatures, secret),
         {:ok, event} <- Jason.decode(payload),
         :ok <- validate_event_scope(event, opts) do
      {:ok, event}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  # A valid signature authenticates the endpoint's delivery, not the local
  # billing account/environment. Never select credentials or tenants from input.
  defp validate_event_scope(event, opts) when is_map(event) do
    account = Keyword.get(opts, :stripe_account)

    mode =
      case Keyword.fetch(opts, :expected_livemode) do
        {:ok, configured} -> configured
        :error -> infer_livemode(opts)
      end

    cond do
      not (is_nil(account) or (is_binary(account) and account != "")) ->
        {:error, :invalid_stripe_account_configuration}

      mode not in [nil, true, false] ->
        {:error, :invalid_livemode_configuration}

      not is_nil(account) and is_nil(mode) ->
        {:error, :missing_livemode_configuration}

      not is_nil(event["context"]) ->
        {:error, :unsupported_event_context}

      event["account"] !== account ->
        {:error, :unauthorized_stripe_account}

      not is_nil(mode) and event["livemode"] !== mode ->
        {:error, :unexpected_livemode}

      Map.has_key?(event, "livemode") and not is_boolean(event["livemode"]) ->
        {:error, :invalid_livemode}

      true ->
        :ok
    end
  end

  defp validate_event_scope(_, _), do: {:error, :invalid_event}

  defp infer_livemode(opts) do
    key =
      Keyword.get(
        opts,
        :api_key,
        Application.get_env(:ash_billing, :stripe_api_key) || System.get_env("STRIPE_SECRET_KEY")
      )

    case resolve_key(key) do
      "sk_live_" <> _ -> true
      "rk_live_" <> _ -> true
      "sk_test_" <> _ -> false
      "rk_test_" <> _ -> false
      _ -> nil
    end
  end

  # Helpers

  defp validate_secret(secret) when is_binary(secret) and byte_size(secret) > 0, do: :ok
  defp validate_secret(_), do: {:error, :missing_webhook_secret}

  defp extract_signature_header(nil), do: {:error, :missing_signature_header}
  defp extract_signature_header(header) when is_binary(header), do: {:ok, header}

  defp parse_header(header) do
    parsed =
      header
      |> String.split(",")
      |> Enum.map(&String.split(&1, "=", parts: 2))
      |> Enum.filter(fn parts -> length(parts) == 2 end)
      |> Enum.map(fn [k, v] -> {String.trim(k), String.trim(v)} end)

    timestamp_str =
      Enum.find_value(parsed, fn
        {"t", v} -> v
        _ -> nil
      end)

    v1_signatures =
      for {"v1", sig} <- parsed, do: sig

    case {timestamp_str, v1_signatures} do
      {t, [_ | _] = sigs} when is_binary(t) ->
        case Integer.parse(t) do
          {timestamp, ""} -> {:ok, timestamp, sigs}
          _ -> {:error, :invalid_timestamp_in_header}
        end

      _ ->
        {:error, :invalid_signature_header}
    end
  end

  defp verify_timestamp(timestamp, tolerance) do
    now = System.system_time(:second)

    if abs(now - timestamp) <= tolerance do
      :ok
    else
      {:error, :timestamp_outside_tolerance}
    end
  end

  defp verify_signature(payload, timestamp, signatures, secret) when is_list(signatures) do
    signed_payload = "#{timestamp}.#{payload}"

    expected_signature =
      :crypto.mac(:hmac, :sha256, secret, signed_payload)
      |> Base.encode16(case: :lower)

    matched? =
      Enum.any?(signatures, fn signature ->
        byte_size(expected_signature) == byte_size(signature) and
          :crypto.hash_equals(expected_signature, signature)
      end)

    if matched? do
      :ok
    else
      {:error, :invalid_signature}
    end
  end

  defp verify_signature(payload, timestamp, signature, secret) when is_binary(signature) do
    verify_signature(payload, timestamp, [signature], secret)
  end

  defp build_req(opts) do
    base_url =
      Keyword.get(
        opts,
        :base_url,
        Application.get_env(:ash_billing, :stripe_base_url, @default_base_url)
      )

    api_key =
      opts
      |> Keyword.get(
        :api_key,
        Application.get_env(:ash_billing, :stripe_api_key) ||
          System.get_env("STRIPE_SECRET_KEY")
      )
      |> resolve_key()

    req_opts = Keyword.get(opts, :req_opts) || Keyword.get(opts, :req_options) || []

    idemp_header =
      case Keyword.get(opts, :idempotency_key) do
        nil -> []
        key when is_binary(key) -> [{"idempotency-key", key}]
      end

    base_opts = [base_url: base_url, headers: idemp_header]

    base_opts =
      if api_key && api_key != "", do: [{:auth, {:bearer, api_key}} | base_opts], else: base_opts

    base_opts
    |> Keyword.merge(req_opts)
    |> Req.new()
    |> then(fn req ->
      case Keyword.get(opts, :stripe_account) do
        nil ->
          req

        account when is_binary(account) and account != "" ->
          Req.Request.put_header(req, "stripe-account", account)
      end
    end)
    |> then(fn req ->
      case Keyword.get(opts, :idempotency_key) do
        nil -> req
        key when is_binary(key) -> Req.Request.put_header(req, "idempotency-key", key)
      end
    end)
  end

  defp resolve_key({module, function, args}) when is_atom(module) and is_atom(function) do
    apply(module, function, args)
  end

  defp resolve_key(fun) when is_function(fun, 0), do: fun.()
  defp resolve_key(key) when is_binary(key), do: key
  defp resolve_key(_), do: nil

  defp extract_error(%{"error" => %{"message" => message}}), do: message
  defp extract_error(body), do: body

  @doc false
  def to_form_params(data, prefix \\ nil)

  def to_form_params(%Ash.CiString{} = ci_string, prefix) do
    [{prefix, to_string(ci_string)}]
  end

  def to_form_params(%_{} = struct, prefix) do
    if String.Chars.impl_for(struct) do
      [{prefix, to_string(struct)}]
    else
      struct
      |> Map.from_struct()
      |> to_form_params(prefix)
    end
  end

  def to_form_params(map, prefix) when is_map(map) do
    Enum.flat_map(map, fn {key, value} ->
      new_prefix = if prefix, do: "#{prefix}[#{key}]", else: "#{key}"
      to_form_params(value, new_prefix)
    end)
  end

  def to_form_params(list, prefix) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.flat_map(fn {value, index} ->
      new_prefix = "#{prefix}[#{index}]"
      to_form_params(value, new_prefix)
    end)
  end

  def to_form_params(value, prefix) do
    [{prefix, to_string(value)}]
  end
end
