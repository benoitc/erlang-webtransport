%% Copyright (c) 2026, Benoit Chesneau.
%% Licensed under the Apache License, Version 2.0.
%%
%% @doc WebTransport Public API
%%
%% This module provides the public API for WebTransport over HTTP/2 and HTTP/3.
%%
%% == Server Usage ==
%%
%% ```
%% %% Start a WebTransport listener
%% {ok, Listener} = webtransport:start_listener(my_listener, #{
%%     transport => h3,
%%     port => 8443,
%%     certfile => "cert.pem",
%%     keyfile => "key.pem",
%%     handler => my_wt_handler
%% }).
%%
%% %% Stop the listener
%% ok = webtransport:stop_listener(my_listener).
%% '''
%%
%% == Client Usage ==
%%
%% ```
%% %% Connect to a WebTransport server
%% {ok, Session} = webtransport:connect("example.com", 443, "/wt", #{
%%     transport => h3
%% }).
%%
%% %% Open a bidirectional stream
%% {ok, Stream} = webtransport:open_stream(Session, bidi).
%%
%% %% Send data
%% ok = webtransport:send(Session, Stream, <<"Hello">>).
%%
%% %% Send with FIN flag
%% ok = webtransport:send(Session, Stream, <<"World">>, fin).
%%
%% %% Send unreliable datagram
%% ok = webtransport:send_datagram(Session, <<"ping">>).
%%
%% %% Close stream
%% ok = webtransport:close_stream(Session, Stream).
%%
%% %% With `flow_control => manual', return receive credit once the
%% %% application has processed what the handler was given
%% ok = webtransport:consume(Session, Stream, byte_size(Data)).
%%
%% %% Close session
%% ok = webtransport:close_session(Session).
%% '''
%%
%% == Handler Behaviour ==
%%
%% See {@link webtransport_handler} for the callback behaviour.
%%
-module(webtransport).

%% Integration API (for embedding in a generic HTTP server)
-export([h3_settings/0, h3_settings/1]).
-export([h2_settings/0, h2_settings/1]).
-export([accept/4]).

%% Server API (convenience: standalone listener)
-export([start_listener/2, stop_listener/1]).
-export([listeners/0, listener_info/1, listener_sockname/1]).
-export([listener_loop/1]).

%% Client API
-export([connect/4, connect/5]).

%% Session API
-export([open_stream/2]).
-export([send/3, send/4]).
-export([send_datagram/2]).
-export([close_stream/2]).
-export([reset_stream/3, stop_sending/3]).
-export([consume/3]).
-export([drain_session/1]).
-export([close_session/1, close_session/2, close_session/3]).
-export([session_info/1]).
-export([early_data_accepted/1]).

-ifdef(TEST).
%% Exported for eunit: lets tests drive the h2 CONNECT-stream data loop with
%% fake connection/session pids to assert it self-terminates.
-export([h2_data_loop/3]).
-endif.

%% Types
-type session() :: pid().
-type stream() :: non_neg_integer().
-type listener_name() :: atom().
-type request() :: #{
    path := binary(),
    authority := binary(),
    headers => [{binary(), binary()}]
}.
%% Who returns receive credit for stream data. `auto' (default): once the
%% handler callback that got the data returns. `manual': only for the bytes
%% the application passes to consume/3.
-type flow_control() :: auto | manual.

-type listener_opts() :: #{
    transport := h2 | h3,
    port := inet:port_number(),
    certfile := file:filename(),
    keyfile := file:filename(),
    handler := module(),
    handler_opts => term(),
    max_data => non_neg_integer(),
    max_streams_bidi => non_neg_integer(),
    max_streams_uni => non_neg_integer(),
    max_send_buffer => non_neg_integer(),
    flow_control => flow_control(),
    %% Bind address / family. `ip' binds the listener socket to a specific
    %% address (IPv4 4-tuple or IPv6 8-tuple); `family' forces `inet' or
    %% `inet6' when no `ip' is given (e.g. the IPv6 wildcard). `socket_opts'
    %% are passed verbatim to the underlying UDP (h3) listener socket.
    ip => inet:ip_address(),
    family => inet | inet6,
    socket_opts => list(),
    %% Per-SNI certificate selection. Invoked per connection with the
    %% ClientHello SNI (RFC 6066 §3); the returned cert/key override the
    %% static `certfile'/`keyfile' for that handshake, letting one listener
    %% present different certificates per hostname. `cert' is a DER binary,
    %% `key' a decoded private-key term, `cert_chain' the DER intermediates.
    %% For h3 it is forwarded to `quic' (>= 1.6.5); for h2 it is adapted to
    %% an `ssl' `sni_fun'. When the callback returns `{error, _}' (or raises)
    %% the static cert is used for h2; for h3 the handshake fails.
    sni_callback => sni_callback(),
    %% `compat_mode' selects which WebTransport HTTP/3 drafts the listener
    %% accepts. Default `auto' accepts http3-17 and -15 (`latest') and the
    %% legacy drafts, draft-02 and http3-07, and picks the matching code
    %% path per CONNECT. Pin to `latest' to refuse legacy clients or to
    %% `legacy_browser_compat' to accept only legacy ones.
    compat_mode => latest | legacy_browser_compat | auto
}.

-type sni_callback() :: fun(
    (ServerName :: binary() | undefined) ->
        {ok, #{cert := binary(), key := term(), cert_chain => [binary()]}}
        | {error, term()}
).

-type connect_opts() :: #{
    transport => h2 | h3,
    flow_control => flow_control(),
    certfile => file:filename(),
    keyfile => file:filename(),
    cacertfile => file:filename(),
    verify => verify_none | verify_peer,
    headers => [{binary(), binary()}],
    timeout => timeout(),
    %% Address-family / dual-stack controls (h3 only), passed through to the
    %% QUIC client. `family' restricts resolution; `happy_eyeballs' toggles
    %% RFC 8305 v6/v4 racing; `connection_attempt_delay' is the stagger in ms.
    family => inet | inet6 | any,
    happy_eyeballs => boolean(),
    connection_attempt_delay => non_neg_integer(),
    %% 0-RTT: a session ticket captured from a prior connection
    %% (`{webtransport, session_ticket, Ticket}'). Opaque term, passed back to
    %% the QUIC layer as-is. h3 only.
    session_ticket => term(),
    %% Socket options for the client socket, as gen_tcp/inet options. On h3
    %% the options that apply to UDP are set on the QUIC socket and TCP-only
    %% ones are ignored; on h2 they are set on the TCP socket under TLS.
    %% Options the library needs to control (`active', `mode', `packet',
    %% `header', the family) and TLS options are ignored.
    socket_opts => [gen_tcp:connect_option()],
    %% Clients pick an explicit compat mode. Default `latest' speaks
    %% http3-17. Use `legacy_browser_compat' only when talking to a known
    %% draft-02 peer (quic-go v0.9 and older), `draft07' for an http3-07
    %% one.
    compat_mode => latest | legacy_browser_compat | draft07
}.

-export_type([session/0, stream/0, request/0, flow_control/0]).
-export_type([listener_name/0, listener_opts/0, connect_opts/0, sni_callback/0]).

-include("webtransport.hrl").

%% ============================================================================
%% Integration API
%% ============================================================================

%% @doc Return HTTP/3 settings to merge into a quic_h3 server configuration.
%%
%% Use this when embedding WebTransport into an existing HTTP/3 server
%% instead of using `start_listener/2'. The returned map contains:
%%
%% - `settings' -- H3 SETTINGS to advertise (wt_enabled, flow control, etc.)
%% - `stream_type_handler' -- claims WT extension streams (0x41 bidi, 0x54 uni)
%% - `h3_datagram_enabled' -- enables QUIC datagrams
%% - `quic_opts' -- QUIC transport params (max_datagram_frame_size, reset_stream_at)
%% - `connection_handler' -- per-connection setup (creates the WT stream router)
%%
%% Merge the result into your quic_h3 server opts:
%% ```
%% Opts = maps:merge(webtransport:h3_settings(), #{
%%     cert => CertDer, key => PrivateKey,
%%     handler => fun my_handler/5
%% }),
%% quic_h3:start_server(my_server, 443, Opts).
%% '''
-spec h3_settings() -> map().
h3_settings() ->
    h3_settings(#{}).

-spec h3_settings(map()) -> map().
h3_settings(Opts) ->
    Settings = h3_server_settings(Opts),
    Claim = wt_stream_type_handler(),
    ConnectionHandler = fun(QuicConnPid) ->
        {ok, Router} = webtransport_h3_router:start(undefined, QuicConnPid),
        ensure_router_table(),
        %% Key the router by the QUIC connection pid. accept/4 derives the
        %% same key from its H3 connection via quic_h3:get_quic_conn/1, so
        %% it resolves this exact router no matter which process calls
        %% accept/4. quic_h3 runs request handlers in a spawned process and
        %% this callback runs in the listener process, so there is no shared
        %% process dictionary to rely on; the embedder may also dispatch
        %% accept/4 to its own per-request worker.
        ets:insert(webtransport_routers, {QuicConnPid, Router}),
        spawn(fun() -> reap_router(QuicConnPid, Router) end),
        #{
            owner => Router,
            stream_type_handler => Claim,
            h3_datagram_enabled => true,
            stream_reset_final_size => true
        }
    end,
    #{
        settings => Settings,
        stream_type_handler => Claim,
        h3_datagram_enabled => true,
        %% http3-17 §5.4: a peer reset reports the stream's final size, so
        %% the session can count it against WT_MAX_DATA.
        stream_reset_final_size => true,
        %% http3-17 §7.1: hold requests until the client's SETTINGS are in.
        defer_requests_until_settings => true,
        %% Tell us when a stream refused at the peer's limit can open.
        notify_streams_available => true,
        quic_opts => #{
            max_datagram_frame_size => 65535,
            reset_stream_at => true
        },
        connection_handler => ConnectionHandler
    }.

%% H3 SETTINGS for a listener. `auto' advertises both the latest-draft and
%% the draft-02 keys: SETTINGS are connection-scoped and sent before any
%% CONNECT, so the server cannot know the client's draft yet. Peers MUST
%% ignore unknown settings (RFC 9114 §7.2.4.1), so the merged shape is
%% wire-safe. Pinning a mode sends only that mode's settings.
h3_server_settings(Opts) ->
    case maps:get(compat_mode, Opts, auto) of
        auto ->
            maps:merge(wt_h3:server_settings(latest, Opts),
                       wt_h3:server_settings(legacy_browser_compat, Opts));
        Mode ->
            wt_h3:server_settings(Mode, Opts)
    end.

%% @doc Return HTTP/2 settings to merge into an h2 server configuration.
%%
%% ```
%% Opts = maps:merge(webtransport:h2_settings(), #{
%%     cert => "cert.pem", key => "key.pem",
%%     handler => fun my_handler/5,
%%     enable_connect_protocol => true
%% }),
%% h2:start_server(443, Opts).
%% '''
-spec h2_settings() -> map().
h2_settings() ->
    h2_settings(#{}).

-spec h2_settings(map()) -> map().
h2_settings(Opts) ->
    #{
        enable_connect_protocol => true,
        settings => h2_wt_settings(Opts)
    }.

%% SETTINGS an h2 endpoint sends for WebTransport (http2-16 §3.1, §4.3.1).
%% SETTINGS_WT_ENABLED has no atom in h2, so it goes under its raw id.
h2_wt_settings(Opts) ->
    StreamData = maps:get(max_stream_data, Opts, ?DEFAULT_MAX_STREAM_DATA),
    #{
        enable_connect_protocol => 1,
        ?SETTINGS_WT_ENABLED_H2 => 1,
        wt_initial_max_data =>
            maps:get(max_data, Opts, ?DEFAULT_MAX_DATA),
        wt_initial_max_streams_bidi =>
            maps:get(max_streams_bidi, Opts, ?DEFAULT_MAX_STREAMS_BIDI),
        wt_initial_max_streams_uni =>
            maps:get(max_streams_uni, Opts, ?DEFAULT_MAX_STREAMS_UNI),
        wt_initial_max_stream_data_uni => StreamData,
        wt_initial_max_stream_data_bidi_local => StreamData,
        wt_initial_max_stream_data_bidi_remote => StreamData
    }.

%% @doc Accept a WebTransport session on an incoming CONNECT request.
%%
%% Call this from your HTTP request handler when you want a particular
%% CONNECT request to become a WebTransport session. The function validates
%% headers, starts the session gen_statem, registers it as the stream
%% handler (like `quic_h3:set_stream_handler/3'), sends 200, and returns
%% `{ok, Session}'.
%%
%% ```
%% my_handler(Conn, StreamId, <<"CONNECT">>, <<"/wt">>, Headers) ->
%%     webtransport:accept(Conn, StreamId, Headers, #{
%%         transport => h3,
%%         handler => my_wt_handler,
%%         handler_opts => #{owner => self()}
%%     });
%% my_handler(Conn, StreamId, <<"GET">>, _Path, _Headers) ->
%%     quic_h3:send_response(Conn, StreamId, 200, []),
%%     quic_h3:send_data(Conn, StreamId, <<"hello">>, true).
%% '''
%%
%% `Opts' takes the session options of {@link start_listener/2}, such as
%% `max_data' and `flow_control'.
-spec accept(pid(), non_neg_integer(), [{binary(), binary()}], map()) ->
    {ok, session()} | {error, term()}.
accept(Conn, StreamId, Headers0, Opts) ->
    Transport = maps:get(transport, Opts, h3),
    Handler = maps:get(handler, Opts, undefined),
    HandlerOpts = maps:get(handler_opts, Opts, #{}),
    Headers = with_request_pseudo(Headers0, undefined, maps:get(path, Opts, undefined)),
    Method = proplists:get_value(<<":method">>, Headers, <<>>),
    case {Handler, Method, valid_flow_control(Opts)} of
        {_, _, false} ->
            {error, {invalid_option, flow_control}};
        {undefined, _, _} ->
            {error, missing_handler};
        {_, <<"CONNECT">>, _} ->
            Router = case Transport of
                h3 -> get_or_create_router(Conn);
                h2 -> undefined
            end,
            accept_connect(Transport, Conn, StreamId, Headers,
                           Handler, HandlerOpts, Opts, Router);
        {_, _, _} ->
            {error, not_connect_method}
    end.

valid_flow_control(Opts) ->
    lists:member(maps:get(flow_control, Opts, auto), [auto, manual]).

%% h2 hands its request handler the method and path as arguments, not as
%% `:method' and `:path' headers. Put them back so every path reads the
%% same header list. Without a method, a request carrying `:protocol' is an
%% extended CONNECT: RFC 8441 §4 allows `:protocol' only there.
with_request_pseudo(Headers, Method0, Path) ->
    Method = case {Method0, proplists:is_defined(<<":protocol">>, Headers)} of
        {undefined, true} -> <<"CONNECT">>;
        {M, _} -> M
    end,
    Add = [{K, V} || {K, V} <- [{<<":method">>, Method}, {<<":path">>, Path}],
                     V =/= undefined, not proplists:is_defined(K, Headers)],
    Add ++ Headers.

%% Turn an extended CONNECT into a session. Shared by accept/4 and the
%% listeners. Steps, in spec order (http3-17 §3.2, http2-16 §3.2):
%% check the request, verify the Origin, check the client's SETTINGS (h3)
%% or WebTransport-Init (h2), negotiate the subprotocol, start the session,
%% then send the 2xx. On h3 the CONNECT stream's buffered capsules are only
%% handed to the session after the 2xx is sent.
accept_connect(Transport, Conn, StreamId, Headers, Handler, HandlerOpts, Opts, Router) ->
    Steps = [
        fun() -> check_connect_request(Transport, Conn, Headers, Opts) end,
        fun(Ctx) -> check_origin(Ctx, Handler, Headers, HandlerOpts) end,
        fun(Ctx) -> check_peer(Transport, Conn, Headers, Ctx) end,
        fun(Ctx) -> check_session_limit(Transport, Router, StreamId, Opts, Ctx) end,
        fun(Ctx) -> select_protocol(Ctx, Handler, Headers, HandlerOpts) end
    ],
    Result = case run_steps(Steps) of
        {ok, Ctx} ->
            start_accepted(Transport, Conn, StreamId, Headers,
                           Handler, HandlerOpts, Opts, Router, Ctx);
        {reject, Status, Body, Reason} ->
            send_reject(Transport, Conn, StreamId, Status, Body),
            {error, Reason};
        {reset, Code, Reason} ->
            %% A malformed request (RFC 9114 §4.1.2, RFC 9113 §8.1.1):
            %% reset the stream.
            _ = case Transport of
                h3 -> quic_h3:cancel(Conn, StreamId, Code);
                h2 -> h2:cancel(Conn, StreamId, Code)
            end,
            {error, Reason}
    end,
    case {Result, Router} of
        {{error, _}, R} when is_pid(R) ->
            %% No session will come for this CONNECT stream: free its slot
            %% and reset any stream that arrived for it.
            ok = webtransport_h3_router:session_gone(R, StreamId);
        _ ->
            ok
    end,
    Result.

run_steps([First | Rest]) ->
    lists:foldl(fun(Step, {ok, Ctx}) -> Step(Ctx);
                   (_Step, Stop) -> Stop
                end, First(), Rest).

%% http3-17 §3.2, http2-16 §3.2: `:scheme' MUST be https.
check_connect_request(Transport, Conn, Headers, Opts) ->
    case proplists:get_value(<<":scheme">>, Headers) of
        <<"https">> -> check_connect_protocol(Transport, Conn, Headers, Opts);
        _ -> {reject, 400, <<"Bad Request: :scheme must be https">>, bad_scheme}
    end.

check_connect_protocol(h3, _Conn, Headers, Opts) ->
    case classify_h3_connect(Headers, maps:get(compat_mode, Opts, auto)) of
        {ok, ClientMode} ->
            {ok, #{compat_mode => ClientMode}};
        {error, Reason} ->
            {reject, 400, iolist_to_binary(io_lib:format("Bad Request: ~p", [Reason])),
             Reason}
    end;
check_connect_protocol(h2, _Conn, Headers, _Opts) ->
    case is_webtransport_request(Headers) of
        true -> {ok, #{}};
        false -> {reject, 400, <<"Bad Request">>, not_webtransport}
    end.

check_origin(Ctx, Handler, Headers, HandlerOpts) ->
    case run_origin_check(Handler, Headers, HandlerOpts) of
        accept -> {ok, Ctx};
        {reject, Status, Body} -> {reject, Status, Body, {rejected, Status}}
    end.

%% h3: http3-17 §3.1 requires the client's SETTINGS and transport
%% parameters to enable HTTP/3 datagrams, QUIC datagrams and
%% RESET_STREAM_AT; otherwise the session is malformed. The client's
%% SETTINGS_WT_ENABLED codepoints pick the draft version, so the server
%% must not process the request before they arrive (§7.1). The listener
%% sets quic's `defer_requests_until_settings' for that; an embedder that
%% did not merge h3_settings/1 may still see a request ahead of them, and it
%% is refused.
check_peer(h3, Conn, _Headers, #{compat_mode := latest} = Ctx) ->
    case quic_h3:get_peer_settings(Conn) of
        undefined ->
            {reset, ?H3_REQUEST_REJECTED, peer_settings_not_received};
        Settings ->
            case wt_h3:validate_client(Conn, Settings) of
                ok ->
                    {ok, Ctx#{wt_draft => wt_h3:select_draft(Settings),
                              peer_settings => Settings}};
                {error, Reason} ->
                    {reset, ?H3_MESSAGE_ERROR, Reason}
            end
    end;
%% Legacy: draft-02 or http3-07, told apart by the client's SETTINGS and
%% the draft-02 header. The listener holds requests until the SETTINGS
%% arrive (http3-07 §3.1); a request an embedder passes on before them is
%% taken as draft-02, as before.
check_peer(h3, Conn, Headers, Ctx) ->
    Settings = case quic_h3:get_peer_settings(Conn) of
        undefined -> #{};
        S -> S
    end,
    {ok, Ctx#{wt_draft => wt_h3:legacy_draft(Headers, Settings),
              peer_settings => Settings}};
%% h2: http2-16 §4.3.2: a WebTransport-Init field that does not parse, or
%% that has an invalid value for a defined key, rejects the request.
check_peer(h2, Conn, Headers, Ctx) ->
    case webtransport_h2:check_tls(Conn) of
        ok ->
            check_h2_init(Conn, Headers, Ctx);
        {error, Reason} ->
            %% http2-16 §7: a request on a connection without TLS 1.3 is
            %% malformed (RFC 9113 §8.1.1: stream error PROTOCOL_ERROR).
            {reset, protocol_error, Reason}
    end.

check_h2_init(Conn, Headers, Ctx) ->
    PeerSettings = h2:get_peer_settings(Conn),
    FromSettings = wt_h2_init:from_settings(PeerSettings),
    case proplists:get_value(<<"webtransport-init">>, Headers) of
        undefined ->
            {ok, Ctx#{wt_draft => h2_16, peer_settings => PeerSettings,
                      peer_stream_data => FromSettings}};
        InitBin ->
            case wt_h2_init:parse(InitBin) of
                {ok, Init} ->
                    {ok, Ctx#{wt_draft => h2_16, peer_settings => PeerSettings,
                              webtransport_init => Init,
                              peer_stream_data =>
                                  wt_h2_init:apply_greater_of(Init, FromSettings)}};
                {error, Reason} ->
                    {reject, 400, <<"Invalid WebTransport-Init">>, Reason}
            end
    end.

%% http3-17 §5.1: without flow control a connection carries one session; a
%% server resets further CONNECT streams with H3_REQUEST_REJECTED. Flow
%% control is in force when both sides sent a non-zero initial limit.
%% http3-07 §3.4: we advertise one session per connection and reset the
%% CONNECT streams above it the same way.
%% Every h3 session holds a slot in the router from here until it registers,
%% so concurrent requests are counted too.
check_session_limit(h3, Router, StreamId, Opts, Ctx) when is_pid(Router) ->
    case webtransport_h3_router:reserve_session(Router, StreamId, alone_required(Opts, Ctx)) of
        ok -> {ok, Ctx};
        {error, busy} -> {reset, ?H3_REQUEST_REJECTED, second_session_without_flow_control}
    end;
check_session_limit(_Transport, _Router, _StreamId, _Opts, Ctx) ->
    {ok, Ctx}.

alone_required(Opts, #{compat_mode := latest} = Ctx) ->
    Peer = maps:get(peer_settings, Ctx, #{}),
    PeerDeclares = lists:any(fun(Id) ->
        case wt_h3:peer_setting(Peer, Id) of
            V when is_integer(V), V > 0 -> true;
            _ -> false
        end
    end, [16#2b61, 16#2b64, 16#2b65]),
    WeDeclare = lists:any(fun(K) -> maps:get(K, Opts, 1) > 0 end,
                          [max_data, max_streams_bidi, max_streams_uni]),
    not (PeerDeclares andalso WeDeclare);
alone_required(_Opts, #{wt_draft := draft07}) ->
    true;
alone_required(_Opts, _Ctx) ->
    false.

%% http3-17 §3.3, http2-16 §3.3: the client lists protocols in
%% WT-Available-Protocols; the handler may pick one, returned in
%% WT-Protocol. A malformed list is ignored.
select_protocol(Ctx, Handler, Headers, HandlerOpts) ->
    Offered = offered_protocols(Headers),
    case code:ensure_loaded(Handler) =:= {module, Handler} andalso
         erlang:function_exported(Handler, select_protocol, 2) of
        false ->
            {ok, Ctx#{protocol => undefined}};
        true ->
            case Handler:select_protocol(Offered, HandlerOpts) of
                {ok, Protocol} when is_binary(Protocol) ->
                    case lists:member(Protocol, Offered) of
                        true -> {ok, Ctx#{protocol => Protocol}};
                        false -> {reject, 500, <<"protocol not offered">>,
                                  {protocol_not_offered, Protocol}}
                    end;
                none ->
                    {ok, Ctx#{protocol => undefined}};
                {reject, Status} when is_integer(Status), Status >= 400, Status < 600 ->
                    {reject, Status, <<"no acceptable protocol">>, {rejected, Status}}
            end
    end.

offered_protocols(Headers) ->
    case proplists:get_value(<<"wt-available-protocols">>, Headers) of
        undefined -> [];
        Bin -> string_list(Bin)
    end.

%% Strings of an SF List. Any member that is not a String makes the whole
%% field ignored (http3-17 §3.3).
string_list(Bin) ->
    case wt_sf:parse_list(Bin) of
        {ok, Members} ->
            case lists:all(fun({string, _}) -> true; (_) -> false end, Members) of
                true -> [S || {string, S} <- Members];
                false -> []
            end;
        {error, _} ->
            []
    end.

start_accepted(Transport, Conn, StreamId, Headers, Handler, HandlerOpts, Opts, Router, Ctx) ->
    Protocol = maps:get(protocol, Ctx),
    Request0 = #{
        path => proplists:get_value(<<":path">>, Headers, <<"/">>),
        authority => proplists:get_value(<<":authority">>, Headers, <<>>),
        headers => Headers,
        wt_draft => maps:get(wt_draft, Ctx)
    },
    Request = case Protocol of
        undefined -> Request0;
        _ -> Request0#{protocol => Protocol}
    end,
    RespHeaders = case Protocol of
        undefined -> [];
        _ -> [{<<"wt-protocol">>, wt_sf:serialize_string(Protocol)}]
    end,
    SessionOpts = maps:merge(HandlerOpts, #{
        request => Request,
        is_server => true,
        handler_opts => HandlerOpts,
        max_data => maps:get(max_data, Opts, ?DEFAULT_MAX_DATA),
        max_stream_data => maps:get(max_stream_data, Opts, ?DEFAULT_MAX_STREAM_DATA),
        max_streams_bidi => maps:get(max_streams_bidi, Opts, ?DEFAULT_MAX_STREAMS_BIDI),
        max_streams_uni => maps:get(max_streams_uni, Opts, ?DEFAULT_MAX_STREAMS_UNI),
        max_send_buffer => maps:get(max_send_buffer, Opts, ?DEFAULT_MAX_SEND_BUFFER),
        flow_control => maps:get(flow_control, Opts, auto),
        %% A listener pinned to legacy mode sends no flow-control SETTINGS.
        declared_flow_control =>
            maps:get(compat_mode, Opts, auto) =/= legacy_browser_compat,
        peer_settings => maps:get(peer_settings, Ctx, #{}),
        peer_stream_data => maps:get(peer_stream_data, Ctx, #{}),
        webtransport_init => maps:get(webtransport_init, Ctx, #{})
    }),
    start_accepted(Transport, Conn, StreamId, Handler, SessionOpts, RespHeaders, Router).

start_accepted(h3, H3Conn, StreamId, Handler, SessionOpts, RespHeaders, Router) ->
    TransportState = webtransport_h3:new(H3Conn, StreamId, Router),
    case webtransport_session:start_link(h3, TransportState, Handler, SessionOpts) of
        {ok, Session} ->
            %% Register with the router before the 2xx: the client may open
            %% streams as soon as it sees it.
            case Router of
                undefined -> ok;
                _ -> webtransport_h3_router:register_session(Router, StreamId, Session)
            end,
            quic_h3:send_response(H3Conn, StreamId, 200, RespHeaders),
            %% http3-17 §3.2: capsules the client sent with the request are
            %% not processed until the 2xx is out. quic buffers them until a
            %% handler registers; with drain_buffer => false it replays them
            %% to the session, in order, ahead of later data.
            _ = quic_h3:set_stream_handler(H3Conn, StreamId, Session,
                                           #{drain_buffer => false}),
            ok = webtransport_session:established(Session),
            {ok, Session};
        {error, Reason} ->
            send_reject(h3, H3Conn, StreamId, 500,
                        iolist_to_binary(io_lib:format("~p", [Reason]))),
            {error, Reason}
    end;
start_accepted(h2, Conn, StreamId, Handler, SessionOpts, RespHeaders, _Router) ->
    TransportState = webtransport_h2:new(Conn, StreamId),
    case webtransport_session:start_link(h2, TransportState, Handler, SessionOpts) of
        {ok, Session} ->
            %% http2-16 §4.3.1: the session uses the client SETTINGS in
            %% effect when the response is sent; h2 returns them from the
            %% same call.
            PeerSettings = case h2:send_response(Conn, StreamId, 200, RespHeaders,
                                                 #{report_peer_settings => true}) of
                {ok, PS} -> PS;
                _ -> h2:get_peer_settings(Conn)
            end,
            %% h2 buffers server stream events until a handler registers.
            StreamWindow = maps:get(max_stream_data, SessionOpts, ?DEFAULT_MAX_STREAM_DATA),
            LoopPid = spawn(fun() ->
                h2_data_loop(Conn, StreamId, Session, [], StreamWindow)
            end),
            _ = h2:set_stream_handler(Conn, StreamId, LoopPid),
            ok = webtransport_session:established(Session, #{peer_settings => PeerSettings}),
            {ok, Session};
        {error, Reason} ->
            send_reject(h2, Conn, StreamId, 500,
                        iolist_to_binary(io_lib:format("~p", [Reason]))),
            {error, Reason}
    end.

send_reject(h3, H3Conn, StreamId, Status, Body) ->
    quic_h3:send_response(H3Conn, StreamId, Status, []),
    quic_h3:send_data(H3Conn, StreamId, Body, true);
send_reject(h2, Conn, StreamId, Status, Body) ->
    h2:send_response(Conn, StreamId, Status, []),
    h2:send_data(Conn, StreamId, Body, true).

%% Find the WT stream router for an H3 connection.
%%
%% The router demuxes extension streams (uni 0x54, bidi 0x41) to sessions.
%% It is keyed by the QUIC connection pid: the `h3_settings/1'
%% connection_handler registers it under the pid it is handed, and accept/4
%% derives the same pid from its H3 connection via `quic_h3:get_quic_conn/1'.
%% Both agree on one router per connection without a shared process
%% dictionary, so accept/4 works from any process (e.g. an embedder's
%% per-request worker).
get_or_create_router(H3Conn) ->
    ensure_router_table(),
    Key = router_key(H3Conn),
    case ets:lookup(webtransport_routers, Key) of
        [{_, Router}] ->
            case is_process_alive(Router) of
                true -> Router;
                false ->
                    ets:delete(webtransport_routers, Key),
                    create_and_register_router(Key)
            end;
        [] ->
            %% No connection_handler ran for this connection (the server was
            %% wired without h3_settings/1). Create a router so the session
            %% still starts; lacking the connection_handler's `owner' it
            %% won't receive peer-opened streams, but that is a caller-side
            %% misconfiguration.
            create_and_register_router(Key)
    end.

%% The registry key shared by the connection_handler and accept/4: the QUIC
%% connection pid behind the H3 connection. The connection_handler is handed
%% this same pid directly, so both sides resolve one router per connection.
router_key(H3Conn) ->
    quic_h3:get_quic_conn(H3Conn).

create_and_register_router(Key) ->
    {ok, Router} = webtransport_h3_router:start(undefined, Key),
    ets:insert(webtransport_routers, {Key, Router}),
    Router.

%% Drop a per-connection router's registry row and stop the router when its
%% QUIC connection ends, so a long-lived embedder doesn't accumulate stale
%% rows or idle router processes. Runs in a throwaway process: the
%% connection_handler that spawns it runs inside the quic listener, which
%% must not block or monitor on its behalf. The {Key, Router} match means a
%% later connection that reuses the pid (and overwrote the row) is left
%% untouched.
reap_router(QuicConnPid, Router) ->
    Ref = erlang:monitor(process, QuicConnPid),
    receive
        {'DOWN', Ref, process, _, _} ->
            %% The table belongs to whichever process first created it; when
            %% an embedder stops its whole listener that owner may be gone
            %% already, and there is nothing left to clean up.
            try ets:match_delete(webtransport_routers, {QuicConnPid, Router})
            catch error:badarg -> ok
            end,
            try gen_server:stop(Router, normal, 5000) catch _:_ -> ok end,
            ok
    end.

ensure_router_table() ->
    case ets:whereis(webtransport_routers) of
        undefined ->
            try
                ets:new(webtransport_routers, [named_table, public, set])
            catch
                error:badarg -> ok  %% race: another process created it
            end;
        _ ->
            ok
    end.

%% ============================================================================
%% Server API
%% ============================================================================

%% @doc Start a WebTransport listener.
%%
%% Options:
%% - `transport' - Required. Either `h2' (HTTP/2) or `h3' (HTTP/3)
%% - `port' - Required. Port to listen on
%% - `certfile' - Required. Path to TLS certificate
%% - `keyfile' - Required. Path to TLS private key
%% - `handler' - Required. Module implementing webtransport_handler behaviour
%% - `handler_opts' - Optional. Initial options passed to handler:init/2
%% - `max_data' - Optional. Initial max session data (default 1MB)
%% - `max_streams_bidi' - Optional. Initial max bidi streams (default 100)
%% - `max_streams_uni' - Optional. Initial max uni streams (default 100)
%% - `flow_control' - Optional. `auto' (default) returns receive credit for
%%   stream data once the handler callback that got it returns; `manual'
%%   only for the bytes passed to {@link consume/3}
%%
-spec start_listener(listener_name(), listener_opts()) ->
    {ok, pid()} | {error, term()}.
start_listener(Name, #{transport := Transport} = Opts) when is_atom(Name) ->
    case validate_listener_opts(Opts) of
        ok ->
            case Transport of
                h2 -> start_h2_listener(Name, Opts);
                h3 -> start_h3_listener(Name, Opts)
            end;
        {error, _} = Err ->
            Err
    end.

%% @doc Stop a WebTransport listener.
-spec stop_listener(listener_name()) -> ok | {error, term()}.
stop_listener(Name) when is_atom(Name) ->
    case whereis(Name) of
        undefined ->
            {error, not_found};
        Pid ->
            case persistent_term:get({webtransport_listener, Name}, undefined) of
                undefined ->
                    {error, not_found};
                #{transport := h2, server_ref := ServerRef} ->
                    h2:stop_server(ServerRef),
                    persistent_term:erase({webtransport_listener, Name}),
                    exit(Pid, shutdown),
                    ok;
                #{transport := h3, server_ref := ServerRef} ->
                    quic_h3:stop_server(ServerRef),
                    persistent_term:erase({webtransport_listener, Name}),
                    exit(Pid, shutdown),
                    ok
            end
    end.

%% @doc List all active listeners.
-spec listeners() -> [listener_name()].
listeners() ->
    %% Get all persistent terms that match our pattern
    [Name || {{webtransport_listener, Name}, _} <- persistent_term:get()].

%% @doc Get information about a listener.
%%
%% The `sockname' field is the bound `{Ip, Port}'. For h3 it is resolved live
%% from the QUIC socket (correct even when bound with port 0 or `inet6'). For
%% h2 it is best-effort (requested address + bound port), since the h2 library
%% does not expose the bound IP.
-spec listener_info(listener_name()) -> {ok, map()} | {error, not_found}.
listener_info(Name) ->
    case persistent_term:get({webtransport_listener, Name}, undefined) of
        undefined ->
            {error, not_found};
        Info ->
            Base = maps:without([server_ref], Info),
            WithSockname = case listener_sockname(Name) of
                {ok, Sockname} -> Base#{sockname => Sockname};
                {error, _} -> Base
            end,
            {ok, WithSockname}
    end.

%% @doc Get the bound `{Ip, Port}' of a listener.
%%
%% For h3, resolved live from the QUIC listener socket. For h2 this is
%% best-effort: the requested bind address (defaulting to the family wildcard)
%% paired with the actual bound port, because the h2 library exposes only the
%% port, not the bound IP.
-spec listener_sockname(listener_name()) ->
    {ok, {inet:ip_address(), inet:port_number()}} | {error, term()}.
listener_sockname(Name) ->
    case persistent_term:get({webtransport_listener, Name}, undefined) of
        undefined ->
            {error, not_found};
        #{transport := h3} ->
            quic:get_server_sockname(Name);
        #{transport := h2, server_ref := ServerRef} = Info ->
            Ip = maps:get(bind_ip, Info, {0, 0, 0, 0}),
            {ok, {Ip, h2:server_port(ServerRef)}}
    end.

%% ============================================================================
%% Client API
%% ============================================================================

%% @doc Connect to a WebTransport server.
%%
%% Options:
%% - `transport' - Optional. Either `h2' or `h3' (default: h3)
%% - `cacertfile' - Optional. CA certificate file for verification
%% - `verify' - Optional. `verify_none' or `verify_peer' (default: verify_peer)
%% - `headers' - Optional. Extra headers to send in CONNECT request
%% - `timeout' - Optional. Connection timeout in ms (default: 30000)
%% - `flow_control' - Optional. `auto' (default) or `manual', as for
%%   {@link start_listener/2}
%% - `socket_opts' - Optional. gen_tcp/inet options for the client socket,
%%   for example `[{ip, {192,168,1,10}}, {recbuf, 262144}]'. On h3 the
%%   options that apply to UDP are used and TCP-only ones (`nodelay',
%%   `keepalive', `linger', `send_timeout', ...) are ignored. On h2 they are
%%   set on the TCP socket and win over the library's defaults. Options the
%%   library controls (`active', `mode', `packet', `header', `inet',
%%   `inet6') and TLS options are ignored on both.
%%
-spec connect(Host, Port, Path, Opts) -> {ok, session()} | {error, term()} when
    Host :: string() | binary() | inet:ip_address(),
    Port :: inet:port_number(),
    Path :: binary(),
    Opts :: connect_opts().
connect(Host, Port, Path, Opts) ->
    connect(Host, Port, Path, Opts, undefined).

%% @doc Connect to a WebTransport server with a custom handler.
-spec connect(Host, Port, Path, Opts, Handler) -> {ok, session()} | {error, term()} when
    Host :: string() | binary() | inet:ip_address(),
    Port :: inet:port_number(),
    Path :: binary(),
    Opts :: connect_opts(),
    Handler :: module() | undefined.
connect(Host, Port, Path, Opts, Handler) ->
    Transport = maps:get(transport, Opts, h3),
    case {valid_flow_control(Opts), Transport} of
        {false, _} -> {error, {invalid_option, flow_control}};
        {true, h2} -> connect_h2(Host, Port, Path, Opts, Handler);
        {true, h3} -> connect_h3(Host, Port, Path, Opts, Handler)
    end.

%% ============================================================================
%% Session API
%% ============================================================================

%% @doc Open a new stream on the session.
-spec open_stream(session(), bidi | uni) -> {ok, stream()} | {error, term()}.
open_stream(Session, Type) when Type =:= bidi; Type =:= uni ->
    webtransport_session:open_stream(Session, Type).

%% @doc Send data on a stream.
-spec send(session(), stream(), iodata()) -> ok | {error, term()}.
send(Session, Stream, Data) ->
    webtransport_session:send(Session, Stream, Data, false).

%% @doc Send data on a stream with optional FIN flag.
%%
%% Bytes beyond the peer's flow-control credit wait in the session. When it
%% already holds `max_send_buffer' bytes (4 MiB by default), a send that
%% cannot go out at once returns `{error, send_buffer_full}'; try again once
%% the peer has read.
-spec send(session(), stream(), iodata(), fin | nofin) -> ok | {error, term()}.
send(Session, Stream, Data, fin) ->
    webtransport_session:send(Session, Stream, Data, true);
send(Session, Stream, Data, nofin) ->
    webtransport_session:send(Session, Stream, Data, false).

%% @doc Send an unreliable datagram.
-spec send_datagram(session(), iodata()) -> ok | {error, term()}.
send_datagram(Session, Data) ->
    webtransport_session:send_datagram(Session, Data).

%% @doc Close a stream gracefully (send FIN).
-spec close_stream(session(), stream()) -> ok | {error, term()}.
close_stream(Session, Stream) ->
    webtransport_session:close_stream(Session, Stream).

%% @doc Abruptly terminate a stream with an error code.
-spec reset_stream(session(), stream(), non_neg_integer()) -> ok | {error, term()}.
reset_stream(Session, Stream, ErrorCode) ->
    webtransport_session:reset_stream(Session, Stream, ErrorCode).

%% @doc Request that the peer stop sending on a stream.
-spec stop_sending(session(), stream(), non_neg_integer()) -> ok | {error, term()}.
stop_sending(Session, Stream, ErrorCode) ->
    webtransport_session:stop_sending(Session, Stream, ErrorCode).

%% @doc Return receive credit for `Bytes' of the data received on `Stream'.
%%
%% Only on a session started with `flow_control => manual'; a no-op
%% otherwise. Stream data is then credited to the peer as the application
%% consumes it, not as the handler receives it: the peer stays one stream
%% window ahead of what was consumed on each stream (QUIC stream credit on
%% HTTP/3, `WT_MAX_STREAM_DATA' on HTTP/2), and one session window ahead
%% across the session (`WT_MAX_DATA', where WebTransport flow control is
%% in force).
%%
%% It never blocks: call it from the handler, from a worker the handler
%% gave the data to, or from any process the session may be calling.
%% Bytes beyond what was received and not yet consumed are ignored. A
%% stream stays in the session until its data is consumed, unless its
%% receive side was reset or stopped; the handler can also return the
%% `{consume, Stream, Bytes}' action.
-spec consume(session(), stream(), non_neg_integer()) -> ok.
consume(Session, Stream, Bytes) when is_integer(Stream), Stream >= 0,
                                     is_integer(Bytes), Bytes >= 0 ->
    webtransport_session:consume(Session, Stream, Bytes).

%% @doc Signal that no new streams will be created.
-spec drain_session(session()) -> ok.
drain_session(Session) ->
    webtransport_session:drain(Session).

%% @doc Close the session gracefully.
-spec close_session(session()) -> ok.
close_session(Session) ->
    close_session(Session, 0, <<>>).

%% @doc Close the session with an error code.
-spec close_session(session(), non_neg_integer()) -> ok.
close_session(Session, ErrorCode) ->
    close_session(Session, ErrorCode, <<>>).

%% @doc Close the session with an error code and reason.
%% http3-17 §6, http2-16 §6.12: the code is 32 bits and the reason is valid
%% UTF-8 of at most 1024 bytes.
-spec close_session(session(), non_neg_integer(), binary()) ->
    ok | {error, reason_too_long | invalid_reason | invalid_error_code}.
close_session(_Session, _ErrorCode, Reason) when byte_size(Reason) > 1024 ->
    {error, reason_too_long};
close_session(_Session, ErrorCode, _Reason) when ErrorCode > 16#ffffffff ->
    {error, invalid_error_code};
close_session(Session, ErrorCode, Reason) ->
    case wt_h3_capsule:valid_close_reason(Reason) of
        true -> webtransport_session:close(Session, ErrorCode, Reason);
        false -> {error, invalid_reason}
    end.

%% @doc Get session information.
-spec session_info(session()) -> {ok, map()} | {error, term()}.
session_info(Session) ->
    webtransport_session:get_info(Session).

%% @doc Report whether the session's connection negotiated 0-RTT early data.
%%
%% Returns `true', `false', or `unknown' for h3 sessions (RFC 9001 §4.6), and
%% `not_supported' for h2. This is connection-level: it reflects whether the
%% QUIC connection used 0-RTT, regardless of whether the WebTransport CONNECT
%% itself rode as early data.
-spec early_data_accepted(session()) -> boolean() | unknown | not_supported.
early_data_accepted(Session) ->
    webtransport_session:early_data_accepted(Session).

%% ============================================================================
%% Internal Functions - Listener Setup
%% ============================================================================

validate_listener_opts(Opts) ->
    Required = [transport, port, certfile, keyfile, handler],
    Missing = [K || K <- Required, not maps:is_key(K, Opts)],
    case {Missing, valid_flow_control(Opts)} of
        {[], true} -> ok;
        {[], false} -> {error, {invalid_option, flow_control}};
        _ -> {error, {missing_options, Missing}}
    end.

%% Build the `extra_socket_opts' list passed to quic for the h3 listener.
%% `quic_listener' infers the socket family from this list (the `inet6' atom
%% or an IPv6 `ip' tuple), so we just assemble the right entries:
%%   - `family => inet6' or an 8-tuple `ip' selects IPv6
%%   - `ip' adds `{ip, Addr}'
%%   - user `socket_opts' are appended verbatim
build_extra_socket_opts(Opts) ->
    Ip = maps:get(ip, Opts, undefined),
    Family = maps:get(family, Opts, inet),
    UserOpts = maps:get(socket_opts, Opts, []),
    Inet6 = (Family =:= inet6) orelse is_ipv6_addr(Ip),
    FamilyOpts = case Inet6 of
        true -> [inet6];
        false -> []
    end,
    IpOpts = case Ip of
        undefined -> [];
        _ -> [{ip, Ip}]
    end,
    FamilyOpts ++ IpOpts ++ UserOpts.

is_ipv6_addr({_, _, _, _, _, _, _, _}) -> true;
is_ipv6_addr(_) -> false.

%% Map our `ip' / `family' listener opts onto the `ip' / `inet6' keys that
%% h2:start_server understands.
add_h2_bind_opts(ServerOpts, Opts) ->
    Ip = maps:get(ip, Opts, undefined),
    Inet6 = (maps:get(family, Opts, inet) =:= inet6) orelse is_ipv6_addr(Ip),
    WithIp = case Ip of
        undefined -> ServerOpts;
        _ -> ServerOpts#{ip => Ip}
    end,
    case Inet6 of
        true -> WithIp#{inet6 => true};
        false -> WithIp
    end.

%% Forward a `sni_callback' into the h3 `quic_opts' map so it reaches
%% `quic:start_server' (quic >= 1.6.5 selects the cert per ClientHello SNI).
maybe_put_sni(Opts, QuicOpts) ->
    case maps:find(sni_callback, Opts) of
        {ok, Fun} -> QuicOpts#{sni_callback => Fun};
        error -> QuicOpts
    end.

%% Adapt a quic-style `sni_callback' to an `ssl' `sni_fun' for the h2 path.
%% `ssl' invokes `sni_fun' only when the ClientHello carries an SNI, so a
%% client with no SNI keeps the static certfile/keyfile.
add_h2_sni_opts(ServerOpts, Opts) ->
    case maps:find(sni_callback, Opts) of
        {ok, Fun} ->
            SniFun = sni_fun_from_callback(Fun),
            UserSslOpts = maps:get(ssl_opts, ServerOpts, []),
            ServerOpts#{ssl_opts => [{sni_fun, SniFun} | UserSslOpts]};
        error ->
            ServerOpts
    end.

%% Wrap the quic-style callback as an `ssl' `sni_fun'. `ssl' passes the
%% ServerName as a charlist; we hand the user a binary. On `{ok, _}' we
%% return the leaf+chain and re-encode the decoded key to the `{Tag, DER}'
%% form `ssl' expects via a `certs_keys' entry. Any other result (or a
%% raised error) aborts the handshake, matching h3's `handshake_failure'.
sni_fun_from_callback(Fun) ->
    fun(ServerName) ->
        ServerNameBin = case ServerName of
            undefined -> undefined;
            _ when is_list(ServerName) -> list_to_binary(ServerName);
            _ when is_binary(ServerName) -> ServerName
        end,
        case Fun(ServerNameBin) of
            {ok, #{cert := Cert, key := Key} = CertMap} when is_binary(Cert) ->
                Chain = maps:get(cert_chain, CertMap, []),
                KeyDer = {element(1, Key), public_key:der_encode(element(1, Key), Key)},
                [{certs_keys, [#{cert => [Cert | Chain], key => KeyDer}]}];
            Other ->
                error({sni_callback_rejected, ServerNameBin, Other})
        end
    end.

%% Resolved default bind address for the stored listener record, used by
%% `listener_sockname/1' / `listener_info/1' when no explicit `ip' was given.
default_bind_ip(Opts) ->
    case maps:get(ip, Opts, undefined) of
        undefined ->
            case (maps:get(family, Opts, inet) =:= inet6) of
                true -> {0, 0, 0, 0, 0, 0, 0, 0};
                false -> {0, 0, 0, 0}
            end;
        Ip ->
            Ip
    end.

start_h2_listener(Name, Opts) ->
    #{
        port := Port,
        certfile := CertFile,
        keyfile := KeyFile,
        handler := Handler
    } = Opts,

    HandlerOpts = maps:get(handler_opts, Opts, #{}),

    %% Create wrapper handler for H2
    H2Handler = make_h2_handler(Handler, HandlerOpts, Opts),

    WtSettings = h2_wt_settings(Opts),
    ServerOpts0 = #{
        cert => CertFile,
        key => KeyFile,
        handler => H2Handler,
        enable_connect_protocol => true,
        settings => WtSettings
    },
    %% h2:start_server reads `ip' / `inet6' from its server-opts map. Map our
    %% `ip' / `family' listener opts onto those keys.
    ServerOpts1 = add_h2_bind_opts(ServerOpts0#{ssl_opts => [{versions, ['tlsv1.3']}]}, Opts),
    %% Per-SNI cert selection: adapt the quic-style `sni_callback' to an `ssl'
    %% `sni_fun' and pass it through `ssl_opts' (h2 merges these on top of its
    %% defaults). When no callback is set the static certfile/keyfile is used.
    ServerOpts = add_h2_sni_opts(ServerOpts1, Opts),

    %% h2:start_server spawn_link's acceptor/manager processes to its caller.
    %% Delegating to a persistent owner process keeps those links on a
    %% long-lived pid so the listener survives after the caller returns.
    case start_h2_server_owner(Name, Port, Handler, ServerOpts) of
        {ok, OwnerPid, ServerRef} ->
            persistent_term:put({webtransport_listener, Name}, #{
                transport => h2,
                port => Port,
                bind_ip => default_bind_ip(Opts),
                handler => Handler,
                server_ref => ServerRef
            }),
            {ok, OwnerPid};
        {error, Reason} ->
            {error, Reason}
    end.

start_h2_server_owner(Name, Port, _Handler, ServerOpts) ->
    Parent = self(),
    Ref = make_ref(),
    OwnerPid = spawn(fun() -> h2_owner_init(Parent, Ref, Name, Port, ServerOpts) end),
    receive
        {Ref, {ok, ServerRef}} ->
            {ok, OwnerPid, ServerRef};
        {Ref, {error, Reason}} ->
            {error, Reason}
    after 5000 ->
        exit(OwnerPid, kill),
        {error, h2_listener_start_timeout}
    end.

h2_owner_init(Parent, Ref, Name, Port, ServerOpts) ->
    case h2:start_server(Port, ServerOpts) of
        {ok, ServerRef} ->
            try register(Name, self()) catch _:_ -> ok end,
            Parent ! {Ref, {ok, ServerRef}},
            h2_owner_loop(Name, ServerRef);
        {error, Reason} ->
            Parent ! {Ref, {error, Reason}}
    end.

h2_owner_loop(Name, ServerRef) ->
    receive
        {stop, _From} ->
            h2:stop_server(ServerRef),
            persistent_term:erase({webtransport_listener, Name}),
            ok;
        _ ->
            h2_owner_loop(Name, ServerRef)
    end.

start_h3_listener(Name, Opts) ->
    #{
        port := Port,
        certfile := CertFile,
        keyfile := KeyFile,
        handler := Handler
    } = Opts,

    HandlerOpts = maps:get(handler_opts, Opts, #{}),

    %% Read and decode certificate and key
    case read_cert_and_key(CertFile, KeyFile) of
        {ok, CertDer, PrivateKey} ->
            Claim = wt_stream_type_handler(),

            %% The router stops when the QUIC connection ends.
            ConnectionHandler = fun(QuicConnPid) ->
                {ok, Router} = webtransport_h3_router:start(undefined, QuicConnPid),
                #{
                    owner => Router,
                    handler => make_h3_handler(Handler, HandlerOpts, Opts, Router),
                    stream_type_handler => Claim,
                    h3_datagram_enabled => true,
                    stream_reset_final_size => true
                }
            end,

            AdvertisedSettings = h3_server_settings(Opts),
            ServerOpts = #{
                cert => CertDer,
                key => PrivateKey,
                handler => make_h3_handler(Handler, HandlerOpts, Opts, undefined),
                settings => AdvertisedSettings,
                %% http3-17 §7.1: hold requests until the client's SETTINGS
                %% are in, since they select the draft version.
                defer_requests_until_settings => true,
                %% Tell us when a stream refused at the peer's limit can open.
                notify_streams_available => true,
                %% `sni_callback' rides inside `quic_opts' so it reaches
                %% `quic:start_server'; `quic_h3' only lifts cert/key from
                %% the top level. quic selects the cert per ClientHello SNI.
                quic_opts => maybe_put_sni(Opts, #{
                    max_datagram_frame_size => 65535,
                    reset_stream_at => true,
                    extra_socket_opts => build_extra_socket_opts(Opts)
                }),
                stream_type_handler => Claim,
                connection_handler => ConnectionHandler
            },

            case quic_h3:start_server(Name, Port, ServerOpts) of
                {ok, ServerRef} ->
                    Pid = spawn(?MODULE, listener_loop, [Name]),
                    register(Name, Pid),
                    persistent_term:put({webtransport_listener, Name}, #{
                        transport => h3,
                        port => Port,
                        bind_ip => default_bind_ip(Opts),
                        handler => Handler,
                        server_ref => ServerRef
                    }),
                    {ok, Pid};
                {error, Reason} ->
                    {error, Reason}
            end;
        {error, Reason} ->
            {error, Reason}
    end.

listener_loop(Name) ->
    receive
        {stop, _From} ->
            persistent_term:erase({webtransport_listener, Name}),
            ok;
        _ ->
            listener_loop(Name)
    end.

%% ============================================================================
%% Internal Functions - Request Handling
%% ============================================================================

handle_h2_request(Conn, StreamId, <<"CONNECT">> = Method, Path, Headers, Handler, HandlerOpts, Opts) ->
    _ = accept_connect(h2, Conn, StreamId, with_request_pseudo(Headers, Method, Path),
                       Handler, HandlerOpts, Opts, undefined),
    ok;
handle_h2_request(Conn, StreamId, _Method, _Path, _Headers, _Handler, _HandlerOpts, _Opts) ->
    h2:send_response(Conn, StreamId, 405, []),
    h2:send_data(Conn, StreamId, <<"Method Not Allowed">>, true).

handle_h3_request(H3Conn, StreamId, <<"CONNECT">>, _Path, Headers,
                  Handler, HandlerOpts, Opts, Router) ->
    _ = accept_connect(h3, H3Conn, StreamId, Headers, Handler, HandlerOpts, Opts, Router),
    ok;
handle_h3_request(H3Conn, StreamId, _Method, _Path, _Headers,
                  _Handler, _HandlerOpts, _Opts, _Router) ->
    quic_h3:send_response(H3Conn, StreamId, 405, []),
    quic_h3:send_data(H3Conn, StreamId, <<"Method Not Allowed">>, true).

%% Defaults to accept when the handler does not export origin_check/2.
run_origin_check(Handler, Headers, Opts) ->
    _ = code:ensure_loaded(Handler),
    case erlang:function_exported(Handler, origin_check, 2) of
        true ->
            try Handler:origin_check(Headers, Opts) of
                accept -> accept;
                {reject, Status, Reason}
                  when is_integer(Status), Status >= 400, Status < 600,
                       is_binary(Reason) ->
                    {reject, Status, Reason};
                Other ->
                    logger:warning("invalid origin_check/2 result: ~p", [Other]),
                    accept
            catch
                Kind:Err:Stk ->
                    logger:warning("origin_check/2 crashed ~p:~p ~p", [Kind, Err, Stk]),
                    {reject, 500, <<"origin check failed">>}
            end;
        false ->
            %% No custom origin_check/2 callback. The drafts (h3 §3.2,
            %% h2 §3.2) require: "the server MUST verify the Origin header
            %% to ensure that the specified origin is allowed". If the
            %% request carries an Origin header (browser client), reject
            %% by default so servers cannot accidentally skip verification.
            %% Non-browser requests (no Origin header) are accepted.
            case proplists:get_value(<<"origin">>, Headers) of
                undefined -> accept;
                _ -> {reject, 403, <<"origin not allowed">>}
            end
    end.

is_webtransport_request(Headers) ->
    case proplists:get_value(<<":protocol">>, Headers) of
        <<"webtransport">> -> true;
        _ -> false
    end.

%% Classify an incoming h3 CONNECT request against the listener's
%% compat_mode. Returns `{ok, ClientMode}' when the request is well-formed
%% and allowed, or `{error, Reason}' when it is malformed or disallowed.
classify_h3_connect(Headers, ListenerMode) ->
    case wt_h3:detect_compat_mode(Headers) of
        {ok, ClientMode} ->
            case allowed_by_listener(ClientMode, ListenerMode) of
                true -> {ok, ClientMode};
                false -> {error, {compat_mode_refused, ClientMode}}
            end;
        {error, _} = Err ->
            Err
    end.

allowed_by_listener(_, auto) -> true;
allowed_by_listener(Mode, Mode) -> true;
allowed_by_listener(_, _) -> false.

%% ============================================================================
%% Internal Functions - Data Loops
%% ============================================================================

-ifdef(TEST).
h2_data_loop(Conn, StreamId, Session) ->
    h2_data_loop(Conn, StreamId, Session, [], ?DEFAULT_MAX_STREAM_DATA).
-endif.

%% `Prefix' are events for the CONNECT stream that reached another process
%% before this loop became the stream's handler; they are handled first, so
%% the order is kept. `StreamWindow' is the session's per-stream receive
%% window (`max_stream_data'): no WT_STREAM capsule may carry more.
h2_data_loop(Conn, StreamId, Session, Prefix, StreamWindow) ->
    %% Monitor both ends so the loop can never orphan: if the h2 connection
    %% dies without a `closed' message, or the session goes away, we exit
    %% instead of blocking in `receive' forever.
    ConnRef = erlang:monitor(process, Conn),
    SessionRef = erlang:monitor(process, Session),
    Loop = {Conn, StreamId, Session, ConnRef, SessionRef},
    Reader = wt_capsule_reader:new(wt_h2_capsule, #{max_stream_data => StreamWindow}),
    case h2_data_events(Prefix, Loop, Reader) of
        {continue, Buf} -> h2_data_loop_receive(Loop, Buf);
        stop -> ok
    end.

h2_data_events([], _Loop, Buf) ->
    {continue, Buf};
h2_data_events([Msg | Rest], Loop, Buf) ->
    case h2_data_event(Msg, Loop, Buf) of
        {continue, Buf1} -> h2_data_events(Rest, Loop, Buf1);
        stop -> stop
    end.

h2_data_loop_receive(Loop, Buf) ->
    receive
        Msg ->
            case h2_data_event(Msg, Loop, Buf) of
                {continue, Buf1} -> h2_data_loop_receive(Loop, Buf1);
                stop -> ok
            end
    end.

%% `Buf' is the capsule reader: it holds what arrived of a capsule that is
%% not whole yet. h2 splits capsules into DATA frames of at most
%% SETTINGS_MAX_FRAME_SIZE (16 KiB by default), so most capsules over that
%% size arrive in pieces.
h2_data_event({h2, Conn, {data, StreamId, Data, IsFin}},
              {Conn, StreamId, Session, ConnRef, SessionRef}, Buf) ->
    case wt_capsule_reader:feed(Data, Buf) of
        {ok, Capsules, Buf1} ->
            lists:foreach(fun({dropped, _}) -> ok;
                             (Capsule) -> dispatch_h2_capsule(Session, Capsule)
                          end,
                          Capsules),
            case {IsFin, wt_capsule_reader:pending(Buf1)} of
                {true, true} ->
                    %% RFC 9297 §3.3: the stream ended inside a capsule.
                    cleanup_data_loop(ConnRef, SessionRef),
                    webtransport_session:handle_capsule(Session, {malformed, <<"truncated capsule">>}),
                    stop;
                {true, false} ->
                    %% http2-16 §3.4: the peer closing the stream ends the
                    %% session.
                    cleanup_data_loop(ConnRef, SessionRef),
                    webtransport_session:handle_capsule(Session, connect_fin),
                    stop;
                {false, _} ->
                    {continue, Buf1}
            end;
        {error, {flow_control, Reason}} ->
            %% http2-16 §6.6: more stream data than the window allows.
            cleanup_data_loop(ConnRef, SessionRef),
            webtransport_session:handle_capsule(Session, {flow_control_error, Reason}),
            stop;
        {error, {malformed, Reason}} ->
            logger:warning("h2 capsule decode error: ~p", [Reason]),
            cleanup_data_loop(ConnRef, SessionRef),
            webtransport_session:handle_capsule(Session, {malformed, malformed_reason(Reason)}),
            stop
    end;
%% Client: the server changed its SETTINGS (notify_peer_settings). http2-16
%% §3.1: SETTINGS_WT_ENABLED above 1 is a connection error of type
%% PROTOCOL_ERROR. Turning it off does not affect this session.
h2_data_event({h2, Conn, {peer_settings, Settings}},
              {Conn, _, Session, ConnRef, SessionRef}, Buf) ->
    case maps:get(?SETTINGS_WT_ENABLED_H2, Settings, 0) of
        V when is_integer(V), V > 1 ->
            _ = h2:goaway(Conn, protocol_error),
            cleanup_data_loop(ConnRef, SessionRef),
            webtransport_session:handle_capsule(
              Session, {connection_error, <<"SETTINGS_WT_ENABLED above 1">>}),
            h2:close(Conn),
            stop;
        _ ->
            {continue, Buf}
    end;
h2_data_event({h2, Conn, {stream_reset, StreamId, _ErrorCode}},
              {Conn, StreamId, Session, ConnRef, SessionRef}, _Buf) ->
    cleanup_data_loop(ConnRef, SessionRef),
    webtransport_session:handle_capsule(Session, connect_reset),
    stop;
%% h2 0.12 always reports the reason; older ones sent the bare atom.
h2_data_event({h2, Conn, Closed}, {Conn, _, Session, ConnRef, SessionRef}, _Buf)
  when Closed =:= closed; element(1, Closed) =:= closed ->
    cleanup_data_loop(ConnRef, SessionRef),
    webtransport_session:close(Session, 0, <<"connection closed">>),
    stop;
h2_data_event({'DOWN', ConnRef, process, _, _}, {_, _, Session, ConnRef, SessionRef}, _Buf) ->
    erlang:demonitor(SessionRef, [flush]),
    webtransport_session:close(Session, 0, <<"connection closed">>),
    stop;
h2_data_event({'DOWN', SessionRef, process, _, _}, {_, _, _, ConnRef, SessionRef}, _Buf) ->
    %% Session is gone; nothing left to forward to. Exit so we don't leak
    %% this process for the life of the h2 connection.
    erlang:demonitor(ConnRef, [flush]),
    stop;
h2_data_event(_Msg, _Loop, Buf) ->
    {continue, Buf}.

malformed_reason(Reason) when is_binary(Reason) -> Reason;
malformed_reason(_) -> <<"malformed capsule">>.

%% Client side: events for the CONNECT stream that reached the connecting
%% process between the 2xx and the data loop taking over the stream.
take_h2_stream_events(Conn, StreamId, Acc) ->
    receive
        {h2, Conn, {Tag, StreamId, _, _}} = Msg when Tag =:= data ->
            take_h2_stream_events(Conn, StreamId, [Msg | Acc]);
        {h2, Conn, {stream_reset, StreamId, _}} = Msg ->
            take_h2_stream_events(Conn, StreamId, [Msg | Acc]);
        {h2, Conn, {peer_settings, _}} = Msg ->
            take_h2_stream_events(Conn, StreamId, [Msg | Acc])
    after 0 ->
        lists:reverse(Acc)
    end.

cleanup_data_loop(ConnRef, SessionRef) ->
    erlang:demonitor(ConnRef, [flush]),
    erlang:demonitor(SessionRef, [flush]).

dispatch_h2_capsule(Session, {wt_stream, WtStreamId, Data}) ->
    %% h2 multiplexes WT streams over CONNECT; peer-opened streams don't get
    %% a separate open signal, so we seed the session's stream map on first
    %% data (handle_stream_opened is idempotent). Direction follows the QUIC
    %% stream-id rule (bit 1 = 0 bidi, 1 = uni) per draft-14.
    webtransport_session:handle_stream_opened(Session, WtStreamId,
                                              webtransport_stream:stream_type(WtStreamId)),
    webtransport_session:handle_stream_data(Session, WtStreamId, Data, false);
dispatch_h2_capsule(Session, {wt_stream_fin, WtStreamId, Data}) ->
    webtransport_session:handle_stream_opened(Session, WtStreamId,
                                              webtransport_stream:stream_type(WtStreamId)),
    webtransport_session:handle_stream_data(Session, WtStreamId, Data, true);
dispatch_h2_capsule(Session, {datagram, Data}) ->
    webtransport_session:handle_datagram_data(Session, Data);
dispatch_h2_capsule(Session, Capsule) ->
    webtransport_session:handle_capsule(Session, Capsule).

%% ============================================================================
%% Internal Functions - Client Connection
%% ============================================================================

connect_h2(Host, Port, Path, Opts0, Handler) ->
    case load_client_tls_files(h2, Opts0) of
        {ok, Opts} -> connect_h2_loaded(Host, Port, Path, Opts, Handler);
        {error, _} = Err -> Err
    end.

connect_h2_loaded(Host, Port, Path, Opts, Handler) ->
    Caller = self(),
    UserHandlerOpts = maps:get(handler_opts, Opts, #{}),
    HandlerOpts = maps:merge(#{owner => Caller}, UserHandlerOpts),
    Opts1 = Opts#{
        ssl_opts => build_h2_ssl_opts(Opts),
        settings => h2_wt_settings(Opts),
        headers => protocol_headers(Opts) ++ maps:get(headers, Opts, []),
        handler_opts => HandlerOpts
    },
    case webtransport_h2:connect(Host, Port, Path, Opts1) of
        {ok, TransportState} ->
            RespHeaders = webtransport_h2:response_headers(TransportState),
            case selected_protocol(Opts1, RespHeaders) of
                {ok, Protocol} ->
                    h2_start_session(TransportState, Path, authority(Host, Port),
                                     RespHeaders, Protocol, Opts1, Handler);
                {error, Reason} ->
                    %% http2-16 §3.3: close the session with WT_ALPN_ERROR.
                    _ = webtransport_h2:close_session(TransportState, ?WT_ALPN_ERROR, <<>>),
                    h2:close(webtransport_h2:h2_conn(TransportState)),
                    {error, Reason}
            end;
        {error, Reason} ->
            {error, Reason}
    end.

h2_start_session(TransportState, Path, Authority, RespHeaders, Protocol, Opts, Handler) ->
    ActualHandler = case Handler of
        undefined -> webtransport_client_handler;
        _ -> Handler
    end,
    Request = client_request(Path, Authority, RespHeaders, Protocol, h2_16),
    SessionOpts = (client_session_opts(Request, Opts))#{
        peer_settings => webtransport_h2:peer_settings(TransportState),
        peer_stream_data => webtransport_h2:peer_stream_data(TransportState)
    },
    case webtransport_session:start_link(h2, TransportState, ActualHandler, SessionOpts) of
        {ok, Session} ->
            H2Conn = webtransport_h2:h2_conn(TransportState),
            StreamId = webtransport_h2:connect_stream_id(TransportState),
            %% Data the server sent right after the 2xx went to us. The loop
            %% waits for it before reading its own mailbox.
            StreamWindow = maps:get(max_stream_data, SessionOpts, ?DEFAULT_MAX_STREAM_DATA),
            LoopPid = spawn(fun() ->
                receive
                    {prefix, Prefix} ->
                        h2_data_loop(H2Conn, StreamId, Session, Prefix, StreamWindow)
                end
            end),
            _ = h2:set_stream_handler(H2Conn, StreamId, LoopPid),
            %% The loop owns the connection from here: it gets its close and
            %% SETTINGS-change events instead of the connecting process.
            _ = h2:controlling_process(H2Conn, LoopPid),
            LoopPid ! {prefix, take_h2_stream_events(H2Conn, StreamId, [])},
            ok = webtransport_session:established(Session),
            {ok, Session};
        {error, _} = Err ->
            Err
    end.

connect_h3(Host, Port, Path, Opts0, Handler) ->
    case load_client_tls_files(h3, Opts0) of
        {ok, Opts} -> connect_h3_loaded(Host, Port, Path, Opts, Handler);
        {error, _} = Err -> Err
    end.

connect_h3_loaded(Host, Port, Path, Opts0, Handler) ->
    Caller = self(),
    UserHandlerOpts = maps:get(handler_opts, Opts0, #{}),
    HandlerOpts = maps:merge(#{owner => Caller}, UserHandlerOpts),
    Opts = Opts0#{handler_opts => HandlerOpts},
    Authority = authority(Host, Port),
    {ok, Router} = webtransport_h3_router:start_link(Caller),
    H3ConnOpts = build_h3_connect_opts(Opts),
    case webtransport_h3_router:client_connect(Router, Host, Port, H3ConnOpts) of
        {ok, H3Conn} ->
            h3_validate_and_request(H3Conn, Authority, Path, Opts, Handler, Router);
        {error, Reason} ->
            %% No H3 connection was established, so the router never started
            %% monitoring one and would otherwise linger (it traps exits, so
            %% the caller link won't reap it). Stop it explicitly.
            _ = gen_server:stop(Router, normal, 5000),
            {error, Reason}
    end.

build_h2_ssl_opts(Opts) ->
    %% Caller socket options go last so the TLS options built here, and an
    %% explicit `ssl_opts', still apply; h2 merges them over its defaults.
    Base = maps:get(ssl_opts, Opts, [])
        ++ client_tcp_socket_opts(maps:get(socket_opts, Opts, [])),
    WithVerify =
        case maps:get(verify, Opts, verify_peer) of
            verify_none -> [{verify, verify_none} | Base];
            verify_peer -> [{verify, verify_peer} | Base]
        end,
    WithCACerts =
        case {maps:find(cacertfile, Opts), maps:find(cacerts, Opts)} of
            {{ok, CAFile}, _} ->
                case read_cacerts_file(CAFile) of
                    {ok, CACerts} -> [{cacerts, CACerts} | WithVerify];
                    _ -> WithVerify
                end;
            {_, {ok, CACerts}} -> [{cacerts, CACerts} | WithVerify];
            _ -> WithVerify
        end,
    WithCert =
        case {maps:find(certfile, Opts), maps:find(cert, Opts)} of
            {{ok, CertFile}, _} -> [{certfile, CertFile} | WithCACerts];
            {_, {ok, CertDer}} -> [{cert, CertDer} | WithCACerts];
            _ -> WithCACerts
        end,
    case {maps:find(keyfile, Opts), maps:find(key, Opts)} of
        {{ok, KeyFile}, _} -> [{keyfile, KeyFile} | WithCert];
        {_, {ok, KeyTerm}} -> [{key, KeyTerm} | WithCert];
        _ -> WithCert
    end.

build_h3_connect_opts(Opts) ->
    %% Client picks a compat_mode explicitly; default `latest' (http3-17).
    %% Clients must not auto-probe the server, so the default is a single
    %% disjoint handshake shape.
    CompatMode = client_compat_mode(Opts),
    WTSettings = wt_h3:client_settings(CompatMode, Opts),
    BaseOpts = #{
        settings => WTSettings,
        sync => true,
        connect_timeout => maps:get(timeout, Opts, 30000),
        verify => maps:get(verify, Opts, verify_peer),
        quic_opts => build_client_quic_opts(Opts),
        h3_datagram_enabled => true,
        stream_reset_final_size => true,
        notify_streams_available => true,
        stream_type_handler => wt_stream_type_handler()
    },
    %% Handle client certificate if provided
    WithCert = case {maps:find(certfile, Opts), maps:find(cert, Opts)} of
        {{ok, CertFile}, _} ->
            case read_cert_file(CertFile) of
                {ok, CertDer} -> BaseOpts#{cert => CertDer};
                _ -> BaseOpts
            end;
        {_, {ok, CertDer}} ->
            BaseOpts#{cert => CertDer};
        _ ->
            BaseOpts
    end,
    %% Handle client key if provided
    WithKey = case {maps:find(keyfile, Opts), maps:find(key, Opts)} of
        {{ok, KeyFile}, _} ->
            case read_key_file(KeyFile) of
                {ok, KeyTerm} -> WithCert#{key => KeyTerm};
                _ -> WithCert
            end;
        {_, {ok, KeyTerm}} ->
            WithCert#{key => KeyTerm};
        _ ->
            WithCert
    end,
    %% Handle CA certificates if provided
    case {maps:find(cacertfile, Opts), maps:find(cacerts, Opts)} of
        {{ok, CAFile}, _} ->
            case read_cacerts_file(CAFile) of
                {ok, CACerts} -> WithKey#{cacerts => CACerts};
                _ -> WithKey
            end;
        {_, {ok, CACerts}} ->
            WithKey#{cacerts => CACerts};
        _ ->
            WithKey
    end.

%% Build the `quic_opts' map for a client h3 connect. Threads the optional
%% IPv6 / Happy Eyeballs controls and a stored 0-RTT `session_ticket' through
%% to quic:connect/4 alongside the WebTransport transport defaults.
build_client_quic_opts(Opts) ->
    Base = #{
        max_datagram_frame_size => 65535,
        reset_stream_at => true
    },
    PassThrough = [family, happy_eyeballs, connection_attempt_delay, session_ticket],
    WithPass = lists:foldl(fun(Key, Acc) ->
        case maps:find(Key, Opts) of
            {ok, Value} -> Acc#{Key => Value};
            error -> Acc
        end
    end, Base, PassThrough),
    case maps:find(socket_opts, Opts) of
        {ok, SocketOpts} -> add_client_udp_socket_opts(SocketOpts, WithPass);
        error -> WithPass
    end.

%% quic appends `extra_socket_opts' to gen_udp:open/2, which rejects TCP-only
%% options, and its socket backend reads only `{ip, _}' from that list and
%% the buffer sizes from the opts map. So keep the UDP options, and also set
%% `recbuf'/`sndbuf' as quic opts so both backends apply them.
add_client_udp_socket_opts(SocketOpts, QuicOpts) ->
    Udp = client_udp_socket_opts(SocketOpts),
    WithBufs = lists:foldl(fun
        ({recbuf, N}, Acc) -> Acc#{recbuf => N};
        ({sndbuf, N}, Acc) -> Acc#{sndbuf => N};
        (_, Acc) -> Acc
    end, QuicOpts, Udp),
    case Udp of
        [] -> WithBufs;
        _ -> WithBufs#{extra_socket_opts => Udp}
    end.

%% The UDP options from a gen_tcp/inet option list (OTP inet:udp_options/0
%% plus the bind address and port). Keys quic sets itself are left out.
client_udp_socket_opts(SocketOpts) ->
    Allowed = [ip, ifaddr, port, tos, tclass, priority, reuseaddr, reuseport,
               reuseport_lb, exclusiveaddruse, sndbuf, recbuf, buffer,
               recvtos, recvtclass, ttl, recvttl, ipv6_v6only, broadcast,
               dontroute, multicast_if, multicast_ttl, multicast_loop,
               add_membership, drop_membership, read_packets, raw,
               high_msgq_watermark, low_msgq_watermark, bind_to_device],
    [Opt || Opt <- SocketOpts, is_tuple(Opt), tuple_size(Opt) >= 2,
            lists:member(element(1, Opt), Allowed)].

%% The TCP options from a gen_tcp/inet option list. Bare atoms (`inet6',
%% `binary') would break h2's option merge and the family comes from the
%% resolved host; `active', `mode', `packet' and `header' belong to h2;
%% anything else, TLS options included, is not a socket option here.
client_tcp_socket_opts(SocketOpts) ->
    Allowed = [ip, ifaddr, port, tos, tclass, priority, reuseaddr, reuseport,
               reuseport_lb, exclusiveaddruse, keepalive, linger, nodelay,
               sndbuf, recbuf, recvtos, recvtclass, ttl, recvttl,
               packet_size, buffer, exit_on_close, high_watermark,
               low_watermark, high_msgq_watermark, low_msgq_watermark,
               send_timeout, send_timeout_close, delay_send, raw,
               show_econnreset, bind_to_device, read_ahead, keepcnt,
               keepidle, keepintvl, user_timeout],
    [Opt || Opt <- SocketOpts, is_tuple(Opt), tuple_size(Opt) >= 2,
            lists:member(element(1, Opt), Allowed)].

%% Format an HTTP `:authority' from a host (string/binary/IP tuple) and port.
%% IPv6 literals and 8-tuple addresses are bracketed per RFC 3986.
authority(Host, Port) when is_tuple(Host) ->
    authority(inet:ntoa(Host), Port);
authority(Host, Port) when is_list(Host) ->
    authority(list_to_binary(Host), Port);
authority(Host, Port) when is_binary(Host) ->
    PortBin = integer_to_binary(Port),
    case is_ipv6_literal(Host) of
        true -> <<"[", Host/binary, "]:", PortBin/binary>>;
        false -> <<Host/binary, ":", PortBin/binary>>
    end.

%% An IPv6 literal contains a colon and no brackets (a bare host or IPv4
%% literal never does). Already-bracketed input is left as-is.
is_ipv6_literal(<<"[", _/binary>>) -> false;
is_ipv6_literal(Host) -> binary:match(Host, <<":">>) =/= nomatch.

%% The draft a client speaks: http3-17 unless told otherwise.
client_compat_mode(Opts) ->
    case maps:get(compat_mode, Opts, latest) of
        legacy_browser_compat -> legacy_browser_compat;
        draft07 -> draft07;
        _ -> latest
    end.

%% Only an http3-17 client sends the flow-control SETTINGS.
client_declares_flow_control(Opts) ->
    client_compat_mode(Opts) =:= latest.

client_draft(Opts) ->
    case client_compat_mode(Opts) of
        latest -> h3_17;
        legacy_browser_compat -> draft02;
        draft07 -> draft07
    end.

h3_validate_and_request(H3Conn, Authority, Path, Opts, Handler, Router) ->
    CompatMode = client_compat_mode(Opts),
    QuicConn = quic_h3:get_quic_conn(H3Conn),
    case wt_h3:validate_wt_support(H3Conn, QuicConn, CompatMode) of
        ok ->
            h3_send_connect(H3Conn, Authority, Path, Opts, Handler, Router, CompatMode);
        {error, {settings_error, _} = Reason} ->
            %% http3-17 §3.1: a SETTINGS_WT_ENABLED above 1 is a connection
            %% error of type H3_SETTINGS_ERROR.
            quic_h3:close(H3Conn, ?H3_SETTINGS_ERROR),
            {error, Reason};
        {error, Reason} ->
            quic_h3:close(H3Conn),
            {error, Reason}
    end.



h3_send_connect(H3Conn, Authority, Path, Opts, Handler, Router, CompatMode) ->
    Deadline = erlang:monotonic_time(millisecond) + maps:get(timeout, Opts, 30000),
    h3_send_connect(H3Conn, Authority, Path, Opts, Handler, Router, CompatMode, Deadline).

h3_send_connect(H3Conn, Authority, Path, Opts, Handler, Router, CompatMode, Deadline) ->
    Headers = protocol_headers(Opts) ++ maps:get(headers, Opts, []),
    case wt_h3:request_session(H3Conn, Authority, Path, Headers, CompatMode) of
        {ok, SessionId} ->
            ok = webtransport_h3_router:expect_session(Router, SessionId),
            h3_await_response(H3Conn, SessionId, Authority, Path, Opts, Handler, Router);
        {error, stream_limit} ->
            %% The server allows no request stream yet: wait for quic_h3 to
            %% say one can open, within the connect timeout.
            case h3_await_stream(H3Conn, Deadline) of
                ok ->
                    h3_send_connect(H3Conn, Authority, Path, Opts, Handler, Router,
                                    CompatMode, Deadline);
                {error, Reason} ->
                    quic_h3:close(H3Conn),
                    {error, Reason}
            end;
        {error, Reason} ->
            quic_h3:close(H3Conn),
            {error, Reason}
    end.

h3_await_stream(H3Conn, Deadline) ->
    receive
        {quic_h3, H3Conn, {streams_available, bidi}} -> ok;
        {quic_h3, H3Conn, {goaway, _}} -> {error, goaway};
        {quic_h3, H3Conn, {closed, _}} -> {error, connection_closed};
        {quic_h3, H3Conn, closed} -> {error, connection_closed}
    after max(0, Deadline - erlang:monotonic_time(millisecond)) ->
        {error, timeout}
    end.

h3_await_response(H3Conn, SessionId, Authority, Path, Opts, Handler, Router) ->
    Timeout = maps:get(timeout, Opts, 30000),
    receive
        {quic_h3, H3Conn, {response, SessionId, Status, Headers}} when Status >= 200, Status < 300 ->
            h3_start_session(H3Conn, SessionId, Authority, Path, Headers, Opts, Handler, Router);
        {quic_h3, H3Conn, {response, SessionId, Status, _Headers}} ->
            quic_h3:close(H3Conn),
            {error, {http_error, Status}};
        %% quic 2.0.0 always reports the reason; older ones send the bare
        %% atom from two of their three close paths.
        {quic_h3, H3Conn, {closed, _Reason}} ->
            {error, connection_closed};
        {quic_h3, H3Conn, closed} ->
            {error, connection_closed}
    after Timeout ->
        quic_h3:close(H3Conn),
        {error, timeout}
    end.

h3_start_session(H3Conn, SessionId, Authority, Path, Headers, Opts, Handler, Router) ->
    case selected_protocol(Opts, Headers) of
        {ok, Protocol} ->
            h3_start_session(H3Conn, SessionId, Authority, Path, Headers, Opts,
                             Handler, Router, Protocol);
        {error, Reason} ->
            %% http3-17 §3.3: close the session with WT_ALPN_ERROR. §6: a
            %% WT_CLOSE_SESSION is followed at once by a FIN.
            Close = wt_h3_capsule:encode(wt_h3_capsule:close_session(?WT_ALPN_ERROR, <<>>)),
            _ = quic_h3:send_data(H3Conn, SessionId, Close, true),
            quic_h3:close(H3Conn),
            {error, Reason}
    end.

h3_start_session(H3Conn, SessionId, Authority, Path, Headers, Opts, Handler, Router,
                 Protocol) ->
    TransportState = webtransport_h3:new(H3Conn, SessionId, Router),
    ActualHandler = case Handler of
        undefined -> webtransport_client_handler;
        _ -> Handler
    end,
    Request = client_request(Path, Authority, Headers, Protocol, client_draft(Opts)),
    SessionOpts = client_session_opts(Request, Opts),
    case webtransport_session:start_link(h3, TransportState, ActualHandler, SessionOpts) of
        {ok, Session} ->
            webtransport_h3_router:register_session(Router, SessionId, Session),
            ok = webtransport_session:established(Session),
            {ok, Session};
        {error, _} = Err ->
            %% Session failed to start after a successful CONNECT. Closing the
            %% H3 connection makes the router stop via its h3_conn monitor, so
            %% neither the connection nor the router is left dangling.
            quic_h3:close(H3Conn),
            Err
    end.

%% WT-Available-Protocols for a client that set `protocols'.
protocol_headers(Opts) ->
    case maps:get(protocols, Opts, []) of
        [] -> [];
        Protocols -> [{<<"wt-available-protocols">>,
                       wt_sf:serialize_string_list(Protocols)}]
    end.

%% http3-17 §3.3, http2-16 §3.3: the server's WT-Protocol must be one we
%% offered; with `require_protocol => true' it must also be present. A
%% WT-Protocol that is not a String is ignored.
selected_protocol(Opts, RespHeaders) ->
    Offered = maps:get(protocols, Opts, []),
    Selected = case proplists:get_value(<<"wt-protocol">>, RespHeaders) of
        undefined -> undefined;
        Bin ->
            case wt_sf:parse_item(Bin) of
                {ok, {string, P}} -> P;
                _ -> undefined
            end
    end,
    case {Selected, maps:get(require_protocol, Opts, false)} of
        {undefined, true} -> {error, {alpn_error, no_protocol}};
        {undefined, false} -> {ok, undefined};
        {P1, _} ->
            case lists:member(P1, Offered) of
                true -> {ok, P1};
                false -> {error, {alpn_error, {not_offered, P1}}}
            end
    end.

client_request(Path, Authority, Headers, Protocol, Draft) ->
    Request = #{path => Path, authority => Authority, headers => Headers,
                wt_draft => Draft},
    case Protocol of
        undefined -> Request;
        _ -> Request#{protocol => Protocol}
    end.

client_session_opts(Request, Opts) ->
    #{
        request => Request,
        is_server => false,
        handler_opts => maps:get(handler_opts, Opts, #{}),
        max_data => maps:get(max_data, Opts, ?DEFAULT_MAX_DATA),
        max_stream_data => maps:get(max_stream_data, Opts, ?DEFAULT_MAX_STREAM_DATA),
        max_streams_bidi => maps:get(max_streams_bidi, Opts, ?DEFAULT_MAX_STREAMS_BIDI),
        max_streams_uni => maps:get(max_streams_uni, Opts, ?DEFAULT_MAX_STREAMS_UNI),
        max_send_buffer => maps:get(max_send_buffer, Opts, ?DEFAULT_MAX_SEND_BUFFER),
        flow_control => maps:get(flow_control, Opts, auto),
        declared_flow_control => client_declares_flow_control(Opts)
    }.

%% ============================================================================
%% Handler Factories
%% ============================================================================

make_h2_handler(Handler, HandlerOpts, Opts) ->
    fun(Conn, StreamId, Method, Path, Headers) ->
        handle_h2_request(Conn, StreamId, Method, Path, Headers, Handler, HandlerOpts, Opts)
    end.

make_h3_handler(Handler, HandlerOpts, Opts, Router) ->
    fun(H3Conn, StreamId, Method, Path, Headers) ->
        handle_h3_request(H3Conn, StreamId, Method, Path, Headers,
                          Handler, HandlerOpts, Opts, Router)
    end.

%% WebTransport streams are claimed with manual receive credit: the peer
%% gets one stream window past what the session has handled, from the
%% first byte, however busy the router is (http3-17 §5.4).
wt_stream_type_handler() ->
    fun
        (uni,  _StreamId, 16#54) -> {claim, #{flow_control => manual}};
        (bidi, _StreamId, 16#41) -> {claim, #{flow_control => manual}};
        (_, _, _) -> ignore
    end.

%% ============================================================================
%% Certificate/Key Helpers
%% ============================================================================

%% @private Read and decode certificate and private key files.
read_cert_and_key(CertFile, KeyFile) ->
    case {file:read_file(CertFile), file:read_file(KeyFile)} of
        {{ok, CertPem}, {ok, KeyPem}} ->
            case public_key:pem_decode(CertPem) of
                [{_, CertDer, _} | _] ->
                    case decode_private_key(KeyPem) of
                        {ok, PrivateKey} ->
                            {ok, CertDer, PrivateKey};
                        {error, Reason} ->
                            {error, {key_decode_failed, Reason}}
                    end;
                [] ->
                    {error, invalid_certificate}
            end;
        {{error, CertErr}, _} ->
            {error, {cert_read_failed, CertErr}};
        {_, {error, KeyErr}} ->
            {error, {key_read_failed, KeyErr}}
    end.

%% @private Decode a PEM-encoded private key.
decode_private_key(PemData) ->
    case public_key:pem_decode(PemData) of
        [{Type, Der, not_encrypted}] ->
            decode_key_entry(Type, Der);
        [{Type, Der, _Cipher}] ->
            decode_key_entry(Type, Der);
        _ ->
            {error, invalid_private_key}
    end.

decode_key_entry('RSAPrivateKey', Der) ->
    {ok, public_key:der_decode('RSAPrivateKey', Der)};
decode_key_entry('ECPrivateKey', Der) ->
    {ok, public_key:der_decode('ECPrivateKey', Der)};
decode_key_entry('PrivateKeyInfo', Der) ->
    {ok, public_key:der_decode('PrivateKeyInfo', Der)};
decode_key_entry(Type, _Der) ->
    {error, {unsupported_key_type, Type}}.

%% @private Read a single certificate from a PEM file.
read_cert_file(CertFile) ->
    case file:read_file(CertFile) of
        {ok, PemData} ->
            case public_key:pem_decode(PemData) of
                [{_, CertDer, _} | _] -> {ok, CertDer};
                [] -> {error, invalid_certificate}
            end;
        {error, Reason} ->
            {error, {cert_read_failed, Reason}}
    end.

%% @private Read a private key from a PEM file.
read_key_file(KeyFile) ->
    case file:read_file(KeyFile) of
        {ok, PemData} ->
            decode_private_key(PemData);
        {error, Reason} ->
            {error, {key_read_failed, Reason}}
    end.

%% Read the client's certificate files before connecting, so a file that
%% cannot be used fails the connect instead of being skipped. A skipped
%% `cacertfile' would leave the default trust store in place of the CAs the
%% caller asked for. Over HTTP/3 the client certificate and key are read
%% here too; over HTTP/2 ssl reads and checks them.
load_client_tls_files(Transport, Opts) ->
    Files = case Transport of
        h3 -> [{cacertfile, cacerts, fun read_cacerts_file/1},
               {certfile, cert, fun read_cert_file/1},
               {keyfile, key, fun read_key_file/1}];
        h2 -> [{cacertfile, cacerts, fun read_cacerts_file/1}]
    end,
    load_tls_files(Files, Opts).

load_tls_files([], Opts) ->
    {ok, Opts};
load_tls_files([{FileKey, Key, Read} | Rest], Opts) ->
    case maps:take(FileKey, Opts) of
        error ->
            load_tls_files(Rest, Opts);
        {File, Opts1} ->
            case Read(File) of
                {ok, Value} -> load_tls_files(Rest, Opts1#{Key => Value});
                {error, Reason} -> {error, {FileKey, File, Reason}}
            end
    end.

%% @private Read CA certificates from a PEM file.
read_cacerts_file(CAFile) ->
    case file:read_file(CAFile) of
        {ok, PemData} ->
            Certs = [Der || {'Certificate', Der, not_encrypted}
                                <- public_key:pem_decode(PemData)],
            case Certs of
                [] -> {error, no_certificates};
                _ -> {ok, Certs}
            end;
        {error, Reason} ->
            {error, {cacerts_read_failed, Reason}}
    end.

%% ============================================================================
%% Eunit
%% ============================================================================

-ifdef(TEST).
-include_lib("eunit/include/eunit.hrl").

%% A client CA, certificate or key file that cannot be used fails the
%% connect; it is never skipped in favour of the default trust store.
load_client_tls_files_test_() ->
    Dir = filename:join(["/tmp", "wt_tls_files_" ++ integer_to_list(erlang:unique_integer([positive]))]),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    NoCerts = filename:join(Dir, "nocerts.pem"),
    ok = file:write_file(NoCerts, <<"not a pem file\n">>),
    Missing = filename:join(Dir, "missing.pem"),
    [
        ?_assertMatch({error, {cacertfile, Missing, _}},
                      load_client_tls_files(h3, #{cacertfile => Missing})),
        ?_assertMatch({error, {cacertfile, Missing, _}},
                      load_client_tls_files(h2, #{cacertfile => Missing})),
        ?_assertEqual({error, {cacertfile, NoCerts, no_certificates}},
                      load_client_tls_files(h3, #{cacertfile => NoCerts})),
        ?_assertEqual({error, {cacertfile, NoCerts, no_certificates}},
                      load_client_tls_files(h2, #{cacertfile => NoCerts})),
        ?_assertMatch({error, {certfile, Missing, _}},
                      load_client_tls_files(h3, #{certfile => Missing})),
        ?_assertMatch({error, {keyfile, Missing, _}},
                      load_client_tls_files(h3, #{keyfile => Missing})),
        %% Over HTTP/2 ssl reads the client certificate and key itself.
        ?_assertEqual({ok, #{certfile => Missing}},
                      load_client_tls_files(h2, #{certfile => Missing})),
        ?_assertEqual({ok, #{verify => verify_none}},
                      load_client_tls_files(h3, #{verify => verify_none}))
    ].

%% Without socket_opts the client opts are the same as before the option.
client_opts_without_socket_opts_test() ->
    ?assertEqual(#{max_datagram_frame_size => 65535, reset_stream_at => true},
                 build_client_quic_opts(#{})),
    ?assertEqual([{verify, verify_peer}], build_h2_ssl_opts(#{})).

%% h3: UDP options reach quic, TCP-only and quic-owned ones are dropped.
client_udp_socket_opts_test() ->
    In = [{ip, {127, 0, 0, 1}}, {nodelay, true}, {keepalive, true},
          {linger, {true, 1}}, {send_timeout, 1000}, {send_timeout_close, true},
          {packet, raw}, {delay_send, true}, {active, true}, {mode, list},
          binary, inet6, {recbuf, 4096}, {tos, 16}],
    Q = build_client_quic_opts(#{socket_opts => In}),
    ?assertEqual([{ip, {127, 0, 0, 1}}, {recbuf, 4096}, {tos, 16}],
                 maps:get(extra_socket_opts, Q)),
    ?assertEqual(4096, maps:get(recbuf, Q)),
    ?assertNot(maps:is_key(sndbuf, Q)),
    %% Only TCP-only options: nothing to pass to quic.
    ?assertEqual(build_client_quic_opts(#{}),
                 build_client_quic_opts(#{socket_opts => [{nodelay, true}]})).

%% h2: TCP options join the TLS opts; h2-owned keys, atoms and TLS options
%% are dropped so they cannot change framing or weaken verification.
client_tcp_socket_opts_test() ->
    In = [{recbuf, 4096}, {nodelay, true}, {active, true}, {mode, list},
          {packet, line}, {header, 2}, inet6, binary, {verify, verify_none},
          {cacerts, []}, {ip, {127, 0, 0, 1}}],
    Ssl = build_h2_ssl_opts(#{socket_opts => In}),
    ?assertEqual([{verify, verify_peer}, {recbuf, 4096}, {nodelay, true},
                  {ip, {127, 0, 0, 1}}], Ssl).

%% A CONNECT refused at the server's stream limit is sent again once
%% quic_h3 says a stream can open, and fails at the timeout otherwise.
h3_connect_waits_for_stream_test_() ->
    Run = fun(Notice) ->
        Owner = self(),
        Conn = spawn(fun() ->
            Reply = fun(R) -> receive {'$gen_call', From, _} -> gen:reply(From, R) end end,
            Reply({error, stream_limit}),
            [Owner ! {quic_h3, self(), {streams_available, bidi}} || Notice],
            Reply({error, refused_again}),
            receive _ -> ok after 500 -> ok end
        end),
        h3_send_connect(Conn, <<"localhost">>, <<"/wt">>, #{timeout => 300},
                        undefined, undefined, latest)
    end,
    [
        ?_assertEqual({error, refused_again}, Run(true)),
        ?_assertEqual({error, timeout}, Run(false))
    ].

%% http3-17 §5.1: a second session on a connection without flow control is
%% refused; with flow control declared by both sides it is accepted.
session_limit_test_() ->
    {ok, Router} = webtransport_h3_router:start_link(),
    NoFc = #{compat_mode => latest},
    WithFc = NoFc#{peer_settings => #{wt_initial_max_data => 1000}},
    %% Alone on the connection: accepted.
    R1 = check_session_limit(h3, Router, 0, #{}, NoFc),
    %% A second CONNECT racing the first, before either registered:
    %% refused without flow control, accepted with it.
    R2 = check_session_limit(h3, Router, 4, #{}, NoFc),
    R3 = check_session_limit(h3, Router, 8, #{}, WithFc),
    %% Draft-02 has no such rule.
    R4 = check_session_limit(h3, Router, 12, #{}, NoFc#{compat_mode => legacy_browser_compat}),
    %% http3-07: we advertise one session per connection.
    R6 = check_session_limit(h3, Router, 20, #{}, #{compat_mode => legacy_browser_compat,
                                                     wt_draft => draft07}),
    %% A refused or failed session frees its slot.
    [ok = webtransport_h3_router:session_gone(Router, Id) || Id <- [0, 8, 12]],
    R5 = check_session_limit(h3, Router, 16, #{}, NoFc),
    gen_server:stop(Router),
    [
        ?_assertMatch({ok, _}, R1),
        ?_assertMatch({reset, ?H3_REQUEST_REJECTED, _}, R2),
        ?_assertMatch({ok, _}, R3),
        ?_assertMatch({ok, _}, R4),
        ?_assertMatch({ok, _}, R5),
        ?_assertMatch({reset, ?H3_REQUEST_REJECTED, _}, R6)
    ].

-endif.
