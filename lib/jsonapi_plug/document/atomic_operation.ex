defmodule JSONAPIPlug.Document.AtomicOperation do
  @moduledoc """
  JSON:API Atomic Operations Extension — Operation Object

  Represents a single operation within an `atomic:operations` request document.

  https://jsonapi.org/ext/atomic/
  """

  alias JSONAPIPlug.{
    Document,
    Document.OperationRef,
    Document.ResourceIdentifierObject,
    Document.ResourceObject,
    Exceptions.InvalidDocument
  }

  @valid_ops ~w(add update remove)
  @reference "https://jsonapi.org/ext/atomic/"

  defmodule InvalidOperation do
    @moduledoc false
    defexception [:message, :status, :pointer]
  end

  @type op :: String.t()

  @type t :: %__MODULE__{
          data:
            ResourceObject.t()
            | ResourceIdentifierObject.t()
            | [ResourceIdentifierObject.t()]
            | nil,
          data_present?: boolean(),
          href: String.t() | nil,
          meta: Document.meta() | nil,
          op: op(),
          ref: OperationRef.t() | nil
        }

  defstruct data: nil, data_present?: false, href: nil, meta: nil, op: nil, ref: nil

  @doc "Deserializes a raw map into an %AtomicOperation{} struct"
  @spec deserialize(Document.payload(), MapSet.t() | nil) :: t() | no_return()
  def deserialize(data, lids \\ nil)

  def deserialize(%{"op" => op} = raw, lids) when op in @valid_ops do
    {ref, href} = deserialize_target(raw)

    if ref && ref.lid && lids && not MapSet.member?(lids, {ref.type, ref.lid}) do
      invalid("Operation 'ref' must refer to a lid introduced by an earlier add")
    end

    data = deserialize_data(Map.fetch(raw, "data"), op, ref, href)
    validate_identity(op, ref, href, data)

    %__MODULE__{
      op: op,
      ref: ref,
      href: href,
      data: data,
      data_present?: Map.has_key?(raw, "data"),
      meta: deserialize_meta(raw)
    }
  end

  def deserialize(%{"op" => _op}, _lids) do
    invalid("Operation 'op' must be one of 'add', 'update', or 'remove'")
  end

  def deserialize(_data, _lids), do: invalid("Operation object must contain an 'op' member")

  @doc false
  @spec with_pointer(non_neg_integer(), (-> result)) :: result when result: var
  def with_pointer(index, fun) do
    fun.()
  rescue
    error in InvalidDocument ->
      reraise %InvalidOperation{
                message: error.message,
                status: error.status,
                pointer: "/atomic:operations/#{index}"
              },
              __STACKTRACE__
  end

  @doc false
  @spec deserialize_result(Document.payload()) :: map()
  def deserialize_result(result) when is_map(result) do
    parsed =
      case Map.fetch(result, "data") do
        {:ok, resource} ->
          case deserialize_resource(resource) do
            %ResourceObject{id: id} = data when is_binary(id) -> %{data: data}
            _ -> invalid("An atomic result resource requires an id")
          end

        :error ->
          %{}
      end

    case deserialize_meta(result) do
      nil -> parsed
      meta -> Map.put(parsed, :meta, meta)
    end
  end

  def deserialize_result(_result), do: invalid("An atomic result must be an object")

  defp deserialize_target(%{"ref" => _, "href" => _}),
    do: invalid("Operation object MUST NOT contain both 'ref' and 'href'")

  defp deserialize_target(%{"ref" => ref}), do: {OperationRef.deserialize(ref), nil}

  defp deserialize_target(%{"href" => href}) when is_binary(href) and href != "" do
    case URI.new(href) do
      {:ok, _uri} -> {nil, href}
      _ -> invalid("Operation 'href' must be a URI-reference")
    end
  end

  defp deserialize_target(%{"href" => _}), do: invalid("Operation 'href' must be a URI-reference")
  defp deserialize_target(_), do: {nil, nil}

  defp deserialize_data(data, op, %OperationRef{relationship: relationship}, _href)
       when not is_nil(relationship),
       do: deserialize_linkage(data, op)

  defp deserialize_data({:ok, data} = entry, op, nil, href)
       when is_binary(href) and (is_list(data) or is_nil(data)),
       do: deserialize_linkage(entry, op)

  defp deserialize_data({:ok, data}, _op, _ref, _href) do
    validate_relationships(data)
    deserialize_resource(data)
  end

  defp deserialize_data(:error, "add", _ref, _href),
    do: invalid("An add operation requires 'data'")

  defp deserialize_data(:error, _op, _ref, _href), do: nil

  defp deserialize_linkage({:ok, data}, _op) when is_list(data),
    do: Enum.map(data, &deserialize_identifier/1)

  defp deserialize_linkage({:ok, nil}, "update"), do: nil

  defp deserialize_linkage({:ok, data}, "update") when is_map(data),
    do: deserialize_identifier(data)

  defp deserialize_linkage(_entry, _op),
    do: invalid("A relationship operation requires resource linkage in 'data'")

  defp deserialize_identifier(%{"type" => type} = data) when is_binary(type) and type != "" do
    validate_identity_members(data)
    unless data["id"] || data["lid"], do: invalid("A resource identifier requires an id or lid")
    ResourceIdentifierObject.deserialize(data)
  end

  defp deserialize_identifier(_data),
    do: invalid("Relationship linkage requires a resource identifier")

  defp deserialize_resource(%{"type" => type} = data) when is_binary(type) and type != "" do
    validate_identity_members(data)

    for member <- ["attributes", "relationships", "links"],
        {:ok, value} <- [Map.fetch(data, member)],
        not is_map(value) do
      invalid("Resource '#{member}' must be an object")
    end

    ResourceObject.deserialize(data)
  end

  defp deserialize_resource(_data),
    do: invalid("Operation 'data' requires a resource object with a type")

  defp validate_relationships(%{"relationships" => relationships}) when is_map(relationships) do
    Enum.each(relationships, fn
      {"@" <> _, _value} ->
        :ok

      {_name, relationship} when is_map(relationship) ->
        deserialize_linkage(Map.fetch(relationship, "data"), "update")

      _ ->
        invalid("A relationship must be an object with resource linkage")
    end)
  end

  defp validate_relationships(_data), do: :ok

  defp validate_identity_members(data) do
    for member <- ["id", "lid"], {:ok, value} <- [Map.fetch(data, member)] do
      unless is_binary(value) and value != "",
        do: invalid("Resource '#{member}' must be a string")
    end
  end

  defp validate_identity("remove", nil, nil, _data),
    do: invalid("A remove operation requires 'ref' or 'href'")

  defp validate_identity("add", %OperationRef{relationship: nil}, _href, _data),
    do: invalid("An add operation can target a collection using 'href'")

  defp validate_identity("update", nil, nil, %ResourceObject{id: nil, lid: nil}),
    do: invalid("An update operation requires an identified target")

  defp validate_identity("update", nil, nil, nil),
    do: invalid("An update operation requires an identified target")

  defp validate_identity(
         _op,
         %OperationRef{relationship: nil} = ref,
         _href,
         %ResourceObject{} = data
       ) do
    if ref.type != data.type || (ref.id && data.id && ref.id != data.id) ||
         (ref.lid && data.lid && ref.lid != data.lid) do
      invalid("Operation 'data' does not match 'ref'", :conflict)
    end
  end

  defp validate_identity(_op, _ref, _href, _data), do: :ok

  defp deserialize_meta(%{"meta" => meta}) when is_map(meta), do: meta
  defp deserialize_meta(%{"meta" => _}), do: invalid("Operation 'meta' must be an object")
  defp deserialize_meta(_data), do: nil

  defp invalid(message, status \\ :bad_request),
    do: raise(InvalidDocument, message: message, status: status, reference: @reference)
end
