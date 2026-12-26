

# The machine has no sockets off its own host, so `https` goes through the `net.fetch` tool,
# as JavaScript's `fetch` does. The host checks each URL and redirect against the view's hosts.
def _https_open(self, req):
    import _native
    from json import dumps, loads

    if req.get_method() != "GET" or req.data is not None:
        raise URLError("only simple HTTPS GET requests are available")
    if not _native.tool():
        raise URLError("no network tool")
    try:
        reply = loads(_native.tool("net.fetch", dumps({"url": req.full_url}), True))
    except RuntimeError as error:
        raise URLError(str(error)) from None
    status = reply["status"]
    response = addinfourl(io.BytesIO(reply["body"].encode()), http.client.HTTPMessage(), req.full_url, status)
    response.msg = response.reason = http.client.responses.get(status, "")
    return response


HTTPHandler.https_open = _https_open
