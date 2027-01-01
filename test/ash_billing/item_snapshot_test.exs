defmodule AshBilling.ItemSnapshotTest do
  use ExUnit.Case, async: true
  alias AshBilling.SubscriptionItems, as: Items

  defp line(id, n), do: %{"id" => id, "price" => %{"id" => "price_" <> id}, "quantity" => n}

  defp snapshot(n),
    do: %{
      "id" => "sub_a",
      "customer" => "cus_a",
      "status" => "active",
      "items" => %{"has_more" => false, "data" => [line("base", 1), line("units", n)]}
    }

  test "quantity changes keep the base intact through replay, delay, reconciliation and cancellation" do
    assert {:ok, first} = Items.reconcile(nil, snapshot(10), 10)
    assert {:ok, next} = Items.reconcile(first, snapshot(12), 11)
    assert next.items["base"] == first.items["base"]
    assert next.items["units"].quantity == 12
    assert map_size(next.items) == 2
    assert {:ok, ^next} = Items.reconcile(next, snapshot(12), 11)
    assert {:ok, ^next} = Items.reconcile(next, snapshot(10), 10)
    assert {:error, :revision_conflict} = Items.reconcile(next, snapshot(11), 11)
    assert {:ok, checked} = Items.reconcile(next, snapshot(12), 12)
    assert {:ok, "units"} = Items.by_price(checked, "price_units")

    assert {:ok, canceled} =
             Items.reconcile(checked, %{snapshot(12) | "status" => "canceled"}, 13)

    assert {:error, :inactive_subscription} = Items.by_price(canceled, "price_units")
    assert {:error, :terminal_subscription} = Items.reconcile(canceled, snapshot(10), 14)
  end

  test "partial pages, duplicate keys and mismatched owners cannot replace a snapshot" do
    {:ok, first} = Items.reconcile(nil, snapshot(10), 1)

    assert {:error, :incomplete_snapshot} =
             Items.reconcile(first, put_in(snapshot(10), ["items", "has_more"], true), 2)

    assert {:error, :identity_mismatch} =
             Items.reconcile(first, %{snapshot(10) | "customer" => "cus_b"}, 2)

    assert {:error, :identity_mismatch} =
             Items.reconcile(first, %{snapshot(10) | "id" => "sub_b"}, 2)

    duplicate = put_in(snapshot(10), ["items", "data"], [line("base", 1), line("base", 2)])
    assert {:error, :duplicate_item} = Items.reconcile(first, duplicate, 2)
    assert {:error, :invalid_item} = Items.reconcile(first, snapshot(-1), 2)
  end

  test "price ambiguity fails closed and a complete replacement removes absent items" do
    other = Map.put(line("base", 1), "id", "second")

    {:ok, first} =
      Items.reconcile(nil, put_in(snapshot(1), ["items", "data"], [line("base", 1), other]), 1)

    assert {:error, :ambiguous_subscription_items} = Items.by_price(first, "price_base")
    {:ok, next} = Items.reconcile(first, snapshot(1), 2)
    refute Map.has_key?(next.items, "second")
    assert {:ok, "base"} = Items.by_price(next, "price_base")
  end
end
