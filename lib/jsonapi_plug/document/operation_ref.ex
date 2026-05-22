defmodule JSONAPIPlug.Document.OperationRef do
  @moduledoc """
  JSON:API Atomic Operations Extension — Operation Ref Object

  Represents the `ref` member of an operation object, used to target a specific
  resource or relationship.

  https://jsonapi.org/ext/atomic/
  """

  alias JSONAPIPlug.{Document, Exceptions.InvalidDocument}

  @type t :: %__MODULE__{
          id: Document.ResourceObject.id() | nil,
          lid: Document.ResourceObject.id() | nil,
          relationship: String.t() | nil,
          type: Document.ResourceObject.type()
        }

  defstruct id: nil, lid: nil, relationship: nil, type: nil

  @doc "Deserializes a raw map into an %OperationRef{} struct"
  @spec deserialize(Document.payload()) :: t() | no_return()
  def deserialize(%{"type" => type} = data)
      when is_binary(type) and byte_size(type) > 0 do
    {id, lid} = deserialize_identity(Map.fetch(data, "id"), Map.fetch(data, "lid"))

    %__MODULE__{
      type: type,
      id: id,
      lid: lid,
      relationship: deserialize_relationship(data)
    }
  end

  def deserialize(_data) do
    raise InvalidDocument,
      message: "Operation 'ref' must contain a non-empty string 'type' member",
      reference: "https://jsonapi.org/ext/atomic/"
  end

  defp deserialize_identity({:ok, id}, :error) when is_binary(id) and id != "", do: {id, nil}
  defp deserialize_identity(:error, {:ok, lid}) when is_binary(lid) and lid != "", do: {nil, lid}

  defp deserialize_identity(_id, _lid) do
    raise InvalidDocument,
      message: "Operation 'ref' must contain either 'id' or 'lid'",
      reference: "https://jsonapi.org/ext/atomic/"
  end

  defp deserialize_relationship(%{"relationship" => rel})
       when is_binary(rel) and byte_size(rel) > 0,
       do: rel

  defp deserialize_relationship(%{"relationship" => _}) do
    raise InvalidDocument,
      message: "Operation 'ref' relationship must be a non-empty string",
      reference: "https://jsonapi.org/ext/atomic/"
  end

  defp deserialize_relationship(_data), do: nil
end
