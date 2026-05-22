defmodule JSONAPIPlug do
  @moduledoc """
  JSONAPIPlug context

  This defines a struct for storing configuration and request data. `JSONAPIPlug.Plug` populates
  its attributes by means of a number of other plug modules used to parse and validate requests
  and stores it in the `Plug.Conn` private assings under the `jsonapi_plug` key.
  """

  alias JSONAPIPlug.{Document, Normalizer, Resource}
  alias JSONAPIPlug.Document.ResourceObject
  alias Plug.Conn

  @typedoc "String case"
  @type case :: :camelize | :dasherize | :underscore

  @typedoc "JSONAPIPlug context"
  @type t :: %__MODULE__{
          allowed_includes: keyword(keyword()),
          config: Keyword.t(),
          base_url: String.t(),
          fields: term(),
          filter: term(),
          include: term(),
          operations: [map()] | nil,
          page: term(),
          params: Conn.params(),
          resource: Resource.t(),
          resource_types: %{String.t() => module()} | nil,
          sort: term()
        }
  defstruct allowed_includes: nil,
            base_url: nil,
            config: nil,
            fields: nil,
            filter: nil,
            include: nil,
            operations: nil,
            page: nil,
            params: nil,
            resource: nil,
            resource_types: nil,
            sort: nil

  @doc """
  JSON:API MIME type

  Returns the JSON:API MIME type.
  """
  @spec mime_type :: String.t()
  def mime_type, do: "application/vnd.api+json"

  @doc """
  Render JSON:API response

  Renders the JSON:API response for the specified Resource.
  """
  @spec render(
          Conn.t(),
          Resource.t() | [Resource.t()] | nil,
          Document.links() | nil,
          Document.meta() | nil,
          Resource.options()
        ) ::
          Document.t() | no_return()
  def render(
        conn,
        resource_or_resources \\ nil,
        links \\ nil,
        meta \\ nil,
        options \\ []
      ) do
    Normalizer.normalize(conn, resource_or_resources, meta, links, options)
    |> Document.serialize()
  end

  @doc """
  Render JSON:API Atomic Operations response

  Renders the `atomic:results` document for a batch of atomic operations.
  Accepts a list of `{resource_or_nil, meta_or_nil}` result tuples, one per operation.

  Returns `nil` when all operations permit an empty result and all results are empty.
  Send that as `204 No Content`; send a document as `200 OK`.
  The caller must return resource data for a creation or update that changes
  resource fields beyond those supplied in the request.

  ## Examples

      # In a controller handling POST /operations
      results = Enum.map(conn.private.jsonapi_plug.operations, fn op ->
        case op.op do
          "add" -> {%Post{id: "1", title: "Hello"}, nil}
          "remove" -> {nil, nil}
        end
      end)

      case render_atomic(conn, results) do
        nil -> send_resp(conn, 204, "")
        document -> json(conn, document)
      end
  """
  @spec render_atomic(
          Conn.t(),
          [{Resource.t() | nil, Document.meta() | nil}],
          Resource.options()
        ) :: Document.t() | nil | no_return()
  def render_atomic(conn, results, options \\ [])

  def render_atomic(%Conn{} = conn, results, options) when is_list(results) do
    operations = conn.private.jsonapi_plug.operations

    unless is_list(operations) and operations != [] and length(results) == length(operations) do
      invalid_atomic_result("There must be one atomic result for each requested operation")
    end

    results =
      Enum.zip_with(operations, results, fn operation, result ->
        serialize_atomic_result(conn, operation, result, options)
      end)

    if Enum.all?(results, &(map_size(&1) == 0)) do
      nil
    else
      Document.serialize(%Document{results: results})
    end
  end

  defp serialize_atomic_result(
         _conn,
         %{op: "add", data: %ResourceObject{id: nil}},
         {nil, _meta},
         _options
       ),
       do:
         invalid_atomic_result(
           "A creation without a client-generated id requires resource data in its result"
         )

  defp serialize_atomic_result(_conn, _operation, {nil, nil}, _options), do: %{}

  defp serialize_atomic_result(_conn, _operation, {nil, meta}, _options) when is_map(meta),
    do: %{meta: meta}

  defp serialize_atomic_result(conn, operation, {resource, meta}, options)
       when not is_nil(resource) and (is_nil(meta) or is_map(meta)) do
    if operation.op == "remove" or
         match?(%{ref: %{relationship: relationship}} when is_binary(relationship), operation) or
         match?(%{data: data} when is_list(data) or is_nil(data), operation) do
      invalid_atomic_result("A removal or relationship operation cannot return resource data")
    end

    resource_object = Normalizer.normalize_atomic_result(conn, resource, options)

    if resource_object.id == "",
      do: invalid_atomic_result("Atomic result resources must have an id")

    if meta, do: %{data: resource_object, meta: meta}, else: %{data: resource_object}
  end

  defp serialize_atomic_result(_conn, _operation, _result, _options),
    do: invalid_atomic_result("Atomic results must contain resource data or meta")

  defp invalid_atomic_result(message),
    do:
      raise(JSONAPIPlug.Exceptions.InvalidDocument,
        message: message,
        reference: "https://jsonapi.org/ext/atomic/"
      )

  @doc """
  Generate relationships link

  Generates the relationships link for a resource.
  """
  @spec url_for_relationship(
          Resource.t() | [Resource.t()],
          Conn.t() | nil,
          ResourceObject.type()
        ) ::
          String.t()
  def url_for_relationship(resource_or_resources, conn, relationship_type) do
    Enum.join([url_for(resource_or_resources, conn), "relationships", relationship_type], "/")
  end

  @doc """
  Generates the resource link

  Generates the resource link for a resource.
  """
  @spec url_for(Resource.t() | [Resource.t()] | nil, Conn.t() | nil) :: String.t()
  def url_for(
        resources,
        %Conn{private: %{jsonapi_plug: %__MODULE__{} = jsonapi_plug}}
      )
      when is_nil(resources) or is_list(resources),
      do: jsonapi_plug.base_url

  def url_for(
        resource,
        %Conn{private: %{jsonapi_plug: %__MODULE__{} = jsonapi_plug}}
      ) do
    Enum.join(
      [
        jsonapi_plug.base_url,
        resource
        |> Map.get(Resource.id_attribute(resource))
        |> to_string()
        |> URI.encode(&URI.char_unreserved?/1)
      ],
      "/"
    )
  end

  @doc """
  Recase resource fields

  Changes the case of resource field names to the specified case, ignoring underscores
  or dashes that are not between letters/numbers.

  ## Examples

      iex> recase("top_posts", :camelize)
      "topPosts"

      iex> recase(:top_posts, :camelize)
      "topPosts"

      iex> recase("_top_posts", :camelize)
      "_topPosts"

      iex> recase("_top__posts_", :camelize)
      "_top__posts_"

      iex> recase("", :camelize)
      ""

      iex> recase("top_posts", :dasherize)
      "top-posts"

      iex> recase("_top_posts", :dasherize)
      "_top-posts"

      iex> recase("_top__posts_", :dasherize)
      "_top__posts_"

      iex> recase("top-posts", :underscore)
      "top_posts"

      iex> recase(:top_posts, :underscore)
      "top_posts"

      iex> recase("-top-posts", :underscore)
      "-top_posts"

      iex> recase("-top--posts-", :underscore)
      "-top--posts-"

      iex> recase("corgiAge", :underscore)
      "corgi_age"
  """
  @spec recase(Resource.field_name() | String.t(), case()) :: String.t()
  def recase(field, case) when is_atom(field) do
    field
    |> to_string()
    |> recase(case)
  end

  def recase("", :camelize), do: ""

  def recase(field, :camelize) do
    [h | t] =
      Regex.split(~r{(?<=[a-zA-Z0-9])[-_](?=[a-zA-Z0-9])}, field)
      |> Enum.filter(&(&1 != ""))

    Enum.join([String.downcase(h) | Enum.map(t, &String.capitalize/1)])
  end

  def recase(field, :dasherize) do
    String.replace(field, ~r/([a-zA-Z0-9])_([a-zA-Z0-9])/, "\\1-\\2")
  end

  def recase(field, :underscore) do
    field
    |> String.replace(~r/([a-zA-Z\d])-([a-zA-Z\d])/, "\\1_\\2")
    |> String.replace(~r/([a-z\d])([A-Z])/, "\\1_\\2")
    |> String.downcase()
  end

  @attribute_schema [
    name: [
      doc: "Maps the resource attribute name to the given key.",
      type: :atom
    ],
    serialize: [
      doc: "Controls wether the attribute is serialized in responses.",
      type: :boolean,
      default: true
    ],
    deserialize: [
      doc: "Controls wether the attribute is deserialized in requests.",
      type: :boolean,
      default: true
    ]
  ]

  @relationship_schema [
    name: [
      doc: "Maps the resource relationship name to the given key.",
      type: :atom
    ],
    many: [
      doc: "Specifies a to many relationship.",
      type: :boolean,
      default: false
    ],
    resource: [
      doc: "Specifies the resource to be used to serialize the relationship",
      type: :atom,
      required: true
    ]
  ]

  @schema NimbleOptions.new!(
            attributes: [
              doc:
                "Resource attributes. This will be used to (de)serialize requests/responses:\n\n" <>
                  NimbleOptions.docs(@attribute_schema, nest_level: 1),
              type:
                {:or,
                 [
                   {:list, :atom},
                   {:keyword_list, [*: [type: [keyword_list: [keys: @attribute_schema]]]]}
                 ]},
              default: []
            ],
            id_attribute: [
              doc: "Attribute on your data to be used as the JSON:API resource id.",
              type: :atom,
              default: :id
            ],
            relationships: [
              doc:
                "Resource relationships. This will be used to (de)serialize requests/responses\n\n" <>
                  NimbleOptions.docs(@relationship_schema, nest_level: 1),
              type: :keyword_list,
              keys: [*: [type: :non_empty_keyword_list, keys: @relationship_schema]],
              default: []
            ],
            type: [
              doc: "Resource type. To be used as the JSON:API resource type value",
              type: :string,
              required: true
            ]
          )

  @doc false
  def resource_options_schema, do: @schema
end
