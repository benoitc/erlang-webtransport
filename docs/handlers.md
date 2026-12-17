# Writing Handlers

Handlers implement the `webtransport_handler` behaviour. The session process
calls your handler's callbacks when events occur (stream data, datagrams,
stream close, etc.).

## Minimal Handler

```erlang
-module(my_handler).
-behaviour(webtransport_handler).

-export([init/3, handle_stream/4, handle_datagram/2,
         handle_stream_closed/3, terminate/2]).

init(_Session, _Req, _Opts) ->
    {ok, #{}}.

handle_stream(Stream, Type, Data, State) ->
    Actions = case Type of
        bidi -> [{send, Stream, <<"echo: ", Data/binary>>}];
        uni  -> []
    end,
    {ok, State, Actions}.

handle_datagram(Data, State) ->
    {ok, State, [{send_datagram, <<"echo: ", Data/binary>>}]}.

handle_stream_closed(_Stream, _Reason, State) ->
    {ok, State}.

terminate(_Reason, _State) ->
    ok.
```

## Callbacks

All callbacks receive the handler state and return `{ok, NewState}`,
`{ok, NewState, Actions}`, or `{stop, Reason, NewState}`.

### `init/3` (required)

Called when a session is established.

```erlang
init(Session, Request, Opts) ->
    {ok, State} | {ok, State, Actions} | {error, Reason}
```

- `Session` -- the session pid, used for `webtransport:open_stream/2`, etc.
- `Request` -- `#{path := binary(), authority := binary(), headers => [{binary(), binary()}], wt_draft => atom(), protocol => binary()}`
- `Opts` -- the `handler_opts` map from the listener or connect call

`Actions` run once the session is established: on a server after the 200 is
sent, on a client once the session is registered. Calls from `init/3` itself
to the session API would deadlock; return actions instead.

`init/2` is a back-compat shim. It is called only when `init/3` is not
exported and loses the `Opts` argument.

### `handle_stream/4` (required)

Called when data arrives on a stream.

```erlang
handle_stream(Stream, Type, Data, State) ->
    {ok, State} | {ok, State, Actions} | {stop, Reason, State}
```

- `Stream` -- stream ID (non-negative integer)
- `Type` -- `bidi` or `uni`
- `Data` -- binary payload

### `handle_stream_fin/4` (optional)

Called when data arrives with the FIN flag (last data on the stream). If not
exported, `handle_stream/4` is called instead.

```erlang
handle_stream_fin(Stream, Type, Data, State) ->
    {ok, State} | {ok, State, Actions} | {stop, Reason, State}
```

### `handle_datagram/2` (required)

Called when an unreliable datagram arrives.

```erlang
handle_datagram(Data, State) ->
    {ok, State} | {ok, State, Actions} | {stop, Reason, State}
```

### `handle_stream_closed/3` (required)

Called when a stream closes or is reset by the peer.

```erlang
handle_stream_closed(Stream, Reason, State) ->
    {ok, State} | {stop, Reason, State}
```

`Reason` is one of:
- `normal` -- clean close
- `{reset, ErrorCode}` -- peer aborted the stream
- `{stop_sending, ErrorCode}` -- peer requested we stop sending
- `{error, Term}` -- transport-level error

### `handle_info/2` (optional)

Called for any Erlang message not handled by the session state machine. Use
this to receive messages from other processes (timers, database replies, etc.)
and return actions.

```erlang
handle_info(Info, State) ->
    {ok, State} | {ok, State, Actions} | {stop, Reason, State}
```

When the peer sends GOAWAY on the connection, over HTTP/3 or HTTP/2, you
receive `{goaway, Id}` here. The session is then draining: you cannot open
new streams, existing streams and datagrams keep working, and the session
ends once its streams are done.

### `handle_action_failed/3` (optional)

Called when an action returned by a callback fails to dispatch (e.g. sending
to an unknown stream). Default behaviour: log via `logger:warning` and
continue.

```erlang
handle_action_failed(Action, Reason, State) ->
    {ok, State} | {stop, Reason, State}
```

### `origin_check/2` (optional)

Called before `init/3` on server-side CONNECT requests. Return `accept` or
`{reject, Status, Reason}` to refuse a session before it starts.

```erlang
origin_check(Headers, Opts) ->
    accept | {reject, 400..599, binary()}
```

When not exported, the default behaviour is:

- **Requests with an `origin` header** (browser clients): rejected with 403.
  The [spec](https://datatracker.ietf.org/doc/html/draft-ietf-webtrans-http3-17#section-3.2)
  requires server-side origin verification.
- **Requests without an `origin` header** (non-browser clients): accepted.

Implement this callback to allow browser origins:

```erlang
origin_check(Headers, _Opts) ->
    case proplists:get_value(<<"origin">>, Headers) of
        <<"https://myapp.example.com">> -> accept;
        _ -> {reject, 403, <<"origin not allowed">>}
    end.
```

### `select_protocol/2` (optional)

Called before `init/3` when you need to pick a subprotocol from the ones the
client offered in `WT-Available-Protocols`. `Offered` is empty when the client
sent none. The value you return is sent back in `WT-Protocol` and appears as
`protocol` in the request map passed to `init/3`.

```erlang
select_protocol(Offered, Opts) ->
    {ok, binary()} | none | {reject, 400..599}
```

```erlang
select_protocol(Offered, _Opts) ->
    case lists:member(<<"chat/2">>, Offered) of
        true -> {ok, <<"chat/2">>};
        false -> {reject, 400}
    end.
```

Return a value that is in `Offered`; anything else fails the request with
500. When not exported, sessions are accepted without a protocol.

### `handle_stream_credit/2` (optional)

Called when a stream of `Type` can be opened again after an `open_stream` of
that type failed:

- with `{error, stream_limit_reached}`: the peer raised the session's stream
  limit;
- with `{error, stream_limit}` (HTTP/3): the QUIC connection, whose stream
  limit all sessions on it share, can open a stream again.

Another session on the same connection may take the stream first, so the
next `open_stream` can still fail; you are told again when it frees up.

```erlang
handle_stream_credit(bidi | uni, State) ->
    {ok, State} | {ok, State, Actions} | {stop, Reason, State}
```

The default client handler forwards it as
`{webtransport, Session, {stream_credit, Type}}`.

### `terminate/2` (required)

Called when the session ends.

```erlang
terminate(Reason, State) -> term()
```

`Reason` is one of:
- `normal` -- clean shutdown
- `{closed, ErrorCode, Message}` -- peer sent `CLOSE_SESSION`
- `{error, Term}` -- error
- `Term` -- other

## Actions

Callbacks can return a list of actions as the third element of the return tuple:

```erlang
handle_stream(Stream, bidi, Data, State) ->
    {ok, State, [
        {send, Stream, <<"echo: ", Data/binary>>},
        {send_datagram, <<"got data">>}
    ]}.
```

| Action | Description |
|--------|-------------|
| `{send, Stream, Data}` | Send data on a stream |
| `{send, Stream, Data, fin}` | Send data and half-close the stream |
| `{send_datagram, Data}` | Send an unreliable datagram |
| `{open_stream, bidi \| uni}` | Open a new stream |
| `{open_stream, bidi \| uni, Data}` | Open a new stream and send `Data` on it |
| `{open_stream, bidi \| uni, Data, fin}` | Open a new stream, send `Data` and half-close it |
| `{close_stream, Stream}` | Half-close a stream (send FIN) |
| `{reset_stream, Stream, ErrorCode}` | Abort a stream with an error code |
| `{stop_sending, Stream, ErrorCode}` | Ask the peer to stop sending |
| `drain_session` | Signal that no new streams will be opened |
| `{close_session, ErrorCode, Reason}` | Close the session |

## Passing Data to Handlers

Use `handler_opts` to pass configuration, owner pids, or context into your
handler's `init/3`:

```erlang
%% Server side
webtransport:start_listener(my_server, #{
    transport => h3,
    port => 4433,
    certfile => "cert.pem",
    keyfile => "key.pem",
    handler => my_handler,
    handler_opts => #{db_pool => my_pool, max_rooms => 50}
}).
```

```erlang
%% In the handler
init(Session, _Req, #{db_pool := Pool, max_rooms := Max}) ->
    {ok, #{session => Session, pool => Pool, max_rooms => Max}}.
```

## Server-Initiated Streams

To open a stream from the server, spawn a helper process. Do not call
`webtransport:open_stream/2` from inside a callback -- the session process
would deadlock (it is a `gen_statem` and `open_stream` is a `call`).

```erlang
handle_info({push_data, Payload}, #{session := Session} = State) ->
    spawn(fun() ->
        {ok, Stream} = webtransport:open_stream(Session, bidi),
        webtransport:send(Session, Stream, Payload, fin)
    end),
    {ok, State}.
```

Or use an action. `{open_stream, Type, Data}` opens a stream and sends
`Data` on it, and `{open_stream, Type, Data, fin}` also half-closes it. Neither
needs the new stream's ID, and neither needs a helper process:

```erlang
handle_info({push_data, Payload}, State) ->
    {ok, State, [{open_stream, uni, Payload, fin}]}.
```

If the stream cannot be opened, or `Data` cannot be sent, `handle_action_failed/3`
gets the action and the reason, and the stream is not left open. A plain
`{open_stream, Type}` still opens a stream without telling the handler its ID;
use `webtransport:open_stream/2` from a helper process when you need the ID.
