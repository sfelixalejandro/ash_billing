defmodule AshBilling.CustomerMethodsTest do
  use ExUnit.Case, async: true
  import Req.Test
  @opts [api_key: "test", req_opts: [plug: {Req.Test, __MODULE__}, retry: false]]
  defp customer(default) do
    expect(__MODULE__, fn conn ->
      assert {"GET", "/v1/customers/cus_org"} == {conn.method, conn.request_path}
      json(conn, %{id: "cus_org", invoice_settings: %{default_payment_method: default}})
    end)
  end

  test "listing selects only masked fields, preserves pagination and does not infer bank verification" do
    customer("pm_bank")

    expect(__MODULE__, fn conn ->
      assert conn.request_path == "/v1/customers/cus_org/payment_methods"

      assert URI.decode_query(conn.query_string) == %{
               "type" => "us_bank_account",
               "starting_after" => "pm_first"
             }

      json(conn, %{
        data: [
          %{
            id: "pm_bank",
            type: "us_bank_account",
            customer: "cus_org",
            us_bank_account: %{last4: "0001", routing_number: "omit"}
          }
        ],
        has_more: true
      })
    end)

    assert {:ok, %{data: [method], has_more: true}} =
             AshBilling.list_payment_methods(
               "cus_org",
               @opts ++ [type: :us_bank_account, starting_after: "pm_first"]
             )

    assert method == %{
             id: "pm_bank",
             type: "us_bank_account",
             last4: "0001",
             invoice_default?: true,
             verification: :unknown
           }
  end

  test "empty card list and provider error" do
    customer(nil)
    expect(__MODULE__, fn conn -> json(conn, %{data: [], has_more: false}) end)
    assert {:ok, %{data: [], has_more: false}} = AshBilling.list_payment_methods("cus_org", @opts)
    expect(__MODULE__, fn conn -> conn |> Plug.Conn.put_status(404) |> json(%{error: "omit"}) end)
    assert {:error, {:provider_error, 404}} = AshBilling.list_payment_methods("cus_org", @opts)
  end

  test "rejects invalid inputs and providers without support" do
    assert {:error, :no_customer_id} = AshBilling.list_payment_methods(nil, @opts)

    assert {:error, :unsupported_operation} =
             AshBilling.list_payment_methods("cus_org", provider: __MODULE__)

    assert {:error, :invalid_customer_id} = AshBilling.list_payment_methods("cus_../", @opts)

    assert {:error, :invalid_payment_method_id} =
             AshBilling.set_default_payment_method("cus_org", "pm_../", @opts)

    assert {:error, :invalid_type} =
             AshBilling.list_payment_methods("cus_org", @opts ++ [type: :cash])
  end

  defp method(owner) do
    expect(__MODULE__, fn conn ->
      assert {"GET", "/v1/payment_methods/pm_card"} == {conn.method, conn.request_path}
      json(conn, %{id: "pm_card", type: "card", customer: owner})
    end)
  end

  test "foreign and detached methods never reach an update" do
    for owner <- [nil, "cus_other"] do
      method(owner)

      assert {:error, :payment_method_not_attached} =
               AshBilling.set_default_payment_method("cus_org", "pm_card", @opts)
    end
  end

  test "updates only the customer default and skips a repeated write" do
    method("cus_org")
    customer(nil)

    expect(__MODULE__, fn conn ->
      assert {"POST", "/v1/customers/cus_org"} == {conn.method, conn.request_path}
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      assert URI.decode_query(body) == %{"invoice_settings[default_payment_method]" => "pm_card"}
      json(conn, %{id: "cus_org", invoice_settings: %{default_payment_method: "pm_card"}})
    end)

    assert :ok = AshBilling.set_default_payment_method("cus_org", "pm_card", @opts)
    method("cus_org")
    customer("pm_card")
    assert :ok = AshBilling.set_default_payment_method("cus_org", "pm_card", @opts)
  end
end
