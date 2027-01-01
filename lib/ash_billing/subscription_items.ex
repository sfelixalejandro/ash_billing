defmodule AshBilling.SubscriptionItems do
  @moduledoc """
  Opt-in, in-memory model of a complete Stripe subscription item snapshot.

  Callers must authenticate events and check tenant and customer ownership first.
  Use the event creation time as the revision. Different events in one second
  cannot be ordered safely. Fetch authoritative state on a revision conflict.
  Persist the result with the parent under the same transaction and lock.
  This module performs no writes and leaves single-item Checkout unchanged.
  """
  @enforce_keys [:subscription_id, :customer_id, :revision, :status, :items]
  defstruct @enforce_keys

  @doc "Replace all items together. Reject incomplete pages and conflicting identities."
  def reconcile(current, snapshot, revision) when is_integer(revision) and revision >= 0 do
    with {:ok, next} <- parse(snapshot, revision) do
      merge(current, next)
    end
  end

  def reconcile(_, _, _), do: {:error, :invalid_revision}

  defp merge(nil, next), do: {:ok, next}

  defp merge(%__MODULE__{} = current, next) do
    cond do
      current.subscription_id != next.subscription_id or current.customer_id != next.customer_id ->
        {:error, :identity_mismatch}

      current.revision > next.revision or current == next ->
        {:ok, current}

      current.revision == next.revision ->
        {:error, :revision_conflict}

      current.status == "canceled" and next.status != "canceled" ->
        {:error, :terminal_subscription}

      true ->
        {:ok, next}
    end
  end

  defp parse(
         %{
           "id" => id,
           "customer" => customer,
           "status" => status,
           "items" => %{"has_more" => false, "data" => items}
         },
         revision
       )
       when is_binary(id) and id != "" and is_binary(customer) and customer != "" and
              is_binary(status) and status != "" and is_list(items) and
              (items != [] or status == "canceled") do
    with {:ok, indexed} <- Enum.reduce_while(items, {:ok, %{}}, &index(&1, &2, id)) do
      {:ok,
       %__MODULE__{
         subscription_id: id,
         customer_id: customer,
         status: status,
         revision: revision,
         items: indexed
       }}
    end
  end

  defp parse(_, _), do: {:error, :incomplete_snapshot}

  defp index(
         %{"id" => key, "price" => %{"id" => price}, "quantity" => quantity} = line,
         {:ok, items},
         parent
       )
       when is_binary(key) and key != "" and is_binary(price) and price != "" and
              is_integer(quantity) and quantity > 0 do
    cond do
      Map.get(line, "subscription", parent) != parent -> {:halt, {:error, :identity_mismatch}}
      Map.has_key?(items, key) -> {:halt, {:error, :duplicate_item}}
      true -> {:cont, {:ok, Map.put(items, key, %{price_id: price, quantity: quantity})}}
    end
  end

  defp index(_, _, _), do: {:halt, {:error, :invalid_item}}

  @doc "Find a unique active item by price. Multiple matches require an explicit item ID."
  def by_price(%__MODULE__{status: status, items: items}, price)
      when status in ["active", "trialing"] do
    case for {id, %{price_id: ^price}} <- items, do: id do
      [id] -> {:ok, id}
      [] -> {:error, :missing_item}
      _ -> {:error, :ambiguous_subscription_items}
    end
  end

  def by_price(%__MODULE__{}, _), do: {:error, :inactive_subscription}
end
