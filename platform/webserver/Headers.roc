import Http

Headers := { fields : Dict(Str, List(Str)) }.{
	from_list : List(Http.Header) -> Headers
	from_list = |headers| {
		var $fields = Dict.empty()
		for { name, value } in headers {
			key = name.with_ascii_lowercased()
			values = $fields.get(key) ?? []
			$fields = $fields.insert(key, values.append(value))
		}
		Headers.{ fields: $fields }
	}

	get : Headers, Str -> Try(Str, [HeaderNotFound])
	get = |headers, name| Headers.get_all(headers, name).get(0).map_err(|_| HeaderNotFound)

	get_all : Headers, Str -> List(Str)
	get_all = |Headers.{ fields }, name| fields.get(name.with_ascii_lowercased()) ?? []
}

example_headers = Headers.from_list([
	{ name: "Accept", value: "application/json" },
	{ name: "X-Other", value: "Mixed Case" },
	{ name: "ACCEPT", value: "text/plain" },
])

expect example_headers.get("Accept") == Ok("application/json")
expect example_headers.get_all("aCcEpT") == ["application/json", "text/plain"]
expect example_headers.get("x-other") == Ok("Mixed Case")
expect example_headers.get("missing") == Err(HeaderNotFound) and example_headers.get_all("missing") == []
