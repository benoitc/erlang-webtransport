%% @doc Test handler that runs the actions it is sent.
%%
%% When the peer sends `<<"ready">>' on a stream, it tells the `owner' its
%% session pid, so the test can send the session `{actions, Actions}' once
%% the session is up. The session then returns those actions from
%% `handle_info/2'. A failed action is forwarded to the owner as
%% `{action_failed, Action, Reason}'.
-module(wt_open_stream_handler).
-behaviour(webtransport_handler).

-export([init/3, handle_stream/4, handle_datagram/2,
         handle_stream_closed/3, handle_info/2, handle_action_failed/3,
         terminate/2]).

-record(state, {owner :: pid(), session :: pid()}).

init(Session, _Req, Opts) ->
    {ok, #state{owner = maps:get(owner, Opts), session = Session}}.

handle_stream(_Stream, _Type, <<"ready">>, #state{owner = Owner, session = Session} = State) ->
    Owner ! {open_stream_handler, Session},
    {ok, State};
handle_stream(_Stream, _Type, _Data, State) ->
    {ok, State}.

handle_datagram(_Data, State) ->
    {ok, State}.

handle_stream_closed(_Stream, _Reason, State) ->
    {ok, State}.

handle_info({actions, Actions}, State) ->
    {ok, State, Actions};
handle_info(_Other, State) ->
    {ok, State}.

handle_action_failed(Action, Reason, #state{owner = Owner} = State) ->
    Owner ! {action_failed, Action, Reason},
    {ok, State}.

terminate(_Reason, _State) ->
    ok.
