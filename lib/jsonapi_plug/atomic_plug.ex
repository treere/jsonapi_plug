defmodule JSONAPIPlug.AtomicPlug do
  @moduledoc """
  Plug pipeline for JSON:API Atomic Operations endpoints

  This plug implements the JSON:API Atomic Operations extension
  (`https://jsonapi.org/ext/atomic`) request handling pipeline:

  1. Enforces that the request method is `POST` (returns 405 otherwise).
  2. Validates `Content-Type` and `Accept` headers via `ContentTypeNegotiation`.
  3. Registers the response `Content-Type` hook via `ResponseContentType`.
  4. Parses and normalizes the `atomic:operations` request body via `AtomicParams`.

  ## Usage

  ```elixir
  plug JSONAPIPlug.AtomicPlug,
    api: MyApp.API,
    resources: [MyApp.Post, MyApp.Comment]
  ```

  After the pipeline runs, `conn.private.jsonapi_plug.operations` holds the
  ordered operations with their normalized params, targets, metadata and data.
  An absent `:data` key is distinct from a `:data` value of `nil`.

  ## Options

  - `api:` (required) — A module `use`-ing `JSONAPIPlug.API`.
  - `resources:` (required) — A list of resource modules used to resolve operation types.
    The JSON:API `type` string of each module is mapped to the module at init time.

  ## Notes

  - Execute operations in order in one transaction and roll back the entire batch on failure.
  - Resolve `href` targets and map each `lid` to its newly assigned resource ID in the transaction.
  - Return positional results using `JSONAPIPlug.render_atomic/3`.
  """

  @options_schema NimbleOptions.new!(
                    api: [
                      doc: "A module use-ing `JSONAPIPlug.API` to provide configuration",
                      type: :atom,
                      required: true
                    ],
                    resources: [
                      doc:
                        "List of resource modules. The JSON:API type of each is resolved at init time.",
                      type: {:list, :atom},
                      required: true
                    ]
                  )

  @typedoc """
  Options:
  #{NimbleOptions.docs(@options_schema)}
  """
  @type options :: keyword()

  use Plug.Builder, copy_opts_to_assign: :jsonapi_plug
  use Plug.ErrorHandler

  require Logger

  alias JSONAPIPlug.{API, Document, Exceptions, Resource}
  alias JSONAPIPlug.Document.AtomicOperation
  alias JSONAPIPlug.Plug.{AtomicParams, ContentTypeNegotiation, ResponseContentType}
  alias Plug.Conn

  @extension "https://jsonapi.org/ext/atomic"

  plug :enforce_post_method
  plug :config
  plug ResponseContentType
  plug ContentTypeNegotiation
  plug :require_atomic_content_type
  plug :prepare_atomic_response
  plug AtomicParams

  @impl Plug
  def init(opts) do
    opts = NimbleOptions.validate!(opts, @options_schema)
    resource_types = build_resource_types(opts[:resources])
    Keyword.put(opts, :resource_types, resource_types)
  end

  @doc false
  def enforce_post_method(%Conn{method: "POST"} = conn, _opts), do: conn

  def enforce_post_method(conn, _opts) do
    conn
    |> put_resp_header("allow", "POST")
    |> put_resp_content_type(JSONAPIPlug.mime_type(), nil)
    |> send_resp(
      405,
      Jason.encode!(%Document{
        errors: [%Document.ErrorObject{status: "405", title: "Method Not Allowed"}]
      })
    )
    |> halt()
  end

  @doc false
  def config(%Conn{} = conn, _options) do
    {options, assigns} = Map.pop!(conn.assigns, :jsonapi_plug)
    config = API.get_config(options[:api])
    config = Keyword.update!(config, :extensions, &Enum.uniq([@extension | &1]))

    %{conn | assigns: assigns}
    |> fetch_query_params()
    |> put_private(:jsonapi_plug, %JSONAPIPlug{
      config: config,
      resource_types: options[:resource_types],
      base_url: build_base_url(conn, options)
    })
  end

  defp require_atomic_content_type(conn, _opts) do
    with [header] <- get_req_header(conn, "content-type"),
         {:ok, "application", "vnd.api+json", %{"ext" => extensions}} <-
           Conn.Utils.media_type(header),
         true <- @extension in String.split(extensions, " ") do
      conn
    else
      _ ->
        raise Exceptions.InvalidHeader,
          status: :unsupported_media_type,
          message:
            "An atomic request must declare the Atomic Operations extension in Content-Type",
          reference: @extension,
          header: "content-type"
    end
  end

  defp prepare_atomic_response(conn, _opts) do
    {extensions, profiles} = conn.private.jsonapi_representation

    conn
    |> put_private(:jsonapi_representation, {Enum.uniq([@extension | extensions]), profiles})
    |> register_before_send(fn conn ->
      case get_resp_header(conn, "content-type") do
        ["application/json"] -> put_resp_content_type(conn, JSONAPIPlug.mime_type(), nil)
        ["application/json;" <> _] -> put_resp_content_type(conn, JSONAPIPlug.mime_type(), nil)
        _ -> conn
      end
    end)
  end

  @impl Plug.ErrorHandler
  def handle_errors(conn, %{kind: :error, reason: %AtomicOperation.InvalidOperation{} = error}) do
    send_error(conn, error.status, %Document.ErrorObject{
      detail: error.message,
      source: %{pointer: error.pointer}
    })
  end

  @impl Plug.ErrorHandler
  def handle_errors(
        conn,
        %{kind: :error, reason: %Exceptions.InvalidDocument{} = exception, stack: _stack}
      ) do
    send_error(conn, exception.status, %Document.ErrorObject{
      detail: "#{exception.message}. See #{exception.reference} for more information."
    })
  end

  def handle_errors(
        conn,
        %{kind: :error, reason: %Exceptions.InvalidHeader{} = exception, stack: _stack}
      ) do
    send_error(conn, exception.status, %Document.ErrorObject{
      detail: "#{exception.message}. See #{exception.reference} for more information.",
      source: %{header: exception.header}
    })
  end

  def handle_errors(conn, error) do
    Logger.error("Unhandled exception in AtomicPlug: #{inspect(error)}")
    send_resp(conn, 500, "Something went wrong")
  end

  defp send_error(conn, code, %Document.ErrorObject{} = error) do
    status_code = Conn.Status.code(code)

    conn
    |> put_resp_content_type(JSONAPIPlug.mime_type(), nil)
    |> send_resp(
      status_code,
      Jason.encode!(%Document{
        errors: [
          %{error | status: to_string(status_code), title: Conn.Status.reason_phrase(status_code)}
        ]
      })
    )
    |> halt()
  end

  defp build_resource_types(resource_modules) do
    Map.new(resource_modules, fn module ->
      resource = struct(module)
      {Resource.type(resource), module}
    end)
  end

  defp build_base_url(conn, options) do
    config = API.get_config(options[:api])

    scheme = to_string(config[:scheme] || conn.scheme)
    host = config[:host] || conn.host

    namespace =
      case config[:namespace] do
        nil -> ""
        ns -> "/" <> ns
      end

    port = config[:port] || conn.port
    port = if port != URI.default_port(scheme), do: port

    to_string(%URI{
      scheme: scheme,
      host: host,
      path: Enum.join([namespace, "operations"], "/"),
      port: port
    })
  end
end
