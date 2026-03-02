%% @doc This provider reads the credentials and config files for the Amazon
%% CLI tools. <a href="https://docs.aws.amazon.com/cli/latest/userguide/cli-config-files.html">
%% This format is documented here</a> but an example might look
%% like:
%%
%% `~/.aws/credentials'
%%
%% <pre>
%% [default]
%% aws_access_key_id = AKIAIOSFODNN7EXAMPLE
%% aws_secret_access_key = wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY
%% aws_session_token = wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLETOKEN
%% </pre>
%%
%% `~/.aws/config'
%%
%% <pre>
%% [default]
%% region = us-east-1
%% </pre>
%%
%% Environment parameters:
%% <ul>
%%   <li> &lt;&lt;"credentials_path"&gt;&gt; - this is the base path to the both CLI configuration files.
%%   And based on this path, credentials file should exist and config file is optional.
%%   By default this is `~/.aws/'</li>
%%   <li> &lt;&lt;"profile"&gt;&gt; - this is the desired profile to use in the credentials file.
%%   By default this is &lt;&lt;"default"&gt;&gt;</li>
%% </ul>
%% @end
-module(aws_credentials_file).
-behaviour(aws_credentials_provider).

-export([fetch/1]).

-spec fetch(aws_credentials_provider:options()) ->
        {ok, aws_credentials:credentials(), aws_credentials_provider:expiration()} |
        {error, any()}.
fetch(Options) ->
    Desired = desired_profile(Options),
    FilePath = get_file_path(Options),
    ConfigPath = does_credentials_file_exist(FilePath, config),
    AllConfigProfiles = maybe_get_config_profiles(ConfigPath),
    ConfigProfile = maps:get(Desired, AllConfigProfiles, #{}),

    case ConfigProfile of
        #{<<"sso_session">> := SessionName} ->
            SessionConfig = maps:get(<<"sso-session ", SessionName/binary>>, AllConfigProfiles, #{}),
            fetch_sso(maps:merge(SessionConfig, ConfigProfile), SessionName);
        #{<<"credential_process">> := Process} ->
            fetch_credential_process(Process, ConfigProfile);
        _ ->
            CredentialPath = does_credentials_file_exist(FilePath, credentials),
            case CredentialPath of
                {error, Error} ->
                    {error, {credentials_file_does_not_exist, Error}};
                _ ->
                    AllCredentialProfiles = maybe_get_config_profiles(CredentialPath),
                    case maps:get(Desired, AllCredentialProfiles, undefined) of
                        undefined ->
                            {error, {desired_profile_not_found, Desired}};
                        #{<<"credential_process">> := Process} ->
                            fetch_credential_process(Process, ConfigProfile);
                        CredentialProfile ->
                            make_credentials(CredentialProfile, ConfigProfile)
                    end
            end
    end.

-spec maybe_get_config_profiles({error, any()} | string()) -> {error, any()} | any().
maybe_get_config_profiles({error, _}) -> #{};
maybe_get_config_profiles(Path) ->
    {ok, F} = file:read_file(Path),
    {ok, AllProfiles} = eini:parse(F),
    AllProfiles.

-spec does_credentials_file_exist(string(), atom()) -> {error, any()} | string().
does_credentials_file_exist({error, _} = Error, _File) -> Error;
does_credentials_file_exist(Path, credentials) ->
    maybe_path_from_env("AWS_SHARED_CREDENTIALS_FILE", check_path_exists(Path ++ "credentials"));
does_credentials_file_exist(Path, config) ->
    maybe_path_from_env("AWS_CONFIG_FILE", check_path_exists(Path ++ "config")).

-spec maybe_path_from_env(string(), string()) -> {error, any()} | string().
maybe_path_from_env(EnvVar, FilePath) ->
    case {os:getenv(EnvVar), FilePath} of
        {false, {error, _} = Error} -> Error;
        {false, Path} -> Path;
        {EnvPath, {error, _}} -> check_path_exists(EnvPath);
        {_, Path} -> Path
    end.

-spec get_file_path(aws_credentials_provider:options()) -> {error, any()} | string().
get_file_path(Options) ->
  case maps:get(credential_path, Options, undefined) of
    undefined -> maybe_add_home("/.aws/");
    Path -> Path
  end.

-spec maybe_add_home(string()) -> string() | {error, any()}.
maybe_add_home(Path) ->
    case os:getenv("HOME") of
        false -> {error, could_not_get_home_directory_from_os_environment};
        Home -> Home ++ Path
    end.


-spec check_path_exists(string()) -> {error, 'file_not_found'} | string().
check_path_exists(Path) ->
    case filelib:is_regular(Path) of
      false -> {error, file_not_found};
      true -> Path
    end.

-spec fetch_credential_process(binary(), map()) ->
        {ok, aws_credentials:credentials(), aws_credentials_provider:expiration()}.
fetch_credential_process(Process, ConfigProfile) ->
    Stdout = os:cmd(binary_to_list(Process)),
    CredResult = jsx:decode(iolist_to_binary(Stdout)),
    CredsMap = maps:from_list(lists:filtermap(
        fun
            ({<<"AccessKeyId">>, V}) -> {true, {<<"aws_access_key_id">>, V}};
            ({<<"SecretAccessKey">>, V}) -> {true, {<<"aws_secret_access_key">>, V}};
            ({<<"SessionToken">>, V}) -> {true, {<<"aws_session_token">>, V}};
            ({<<"Expiration">>, V}) -> {true, {<<"aws_expiration">>, V}};
            (_) -> false
        end, maps:to_list(CredResult))),
    make_credentials(CredsMap, ConfigProfile).

-spec make_credentials(map(), map()) ->
        {ok, aws_credentials:credentials(), aws_credentials_provider:expiration()}.
make_credentials(Profile, ConfigProfile) ->
    Region = maps:get(<<"region">>, ConfigProfile, undefined),
    Creds = case maps:is_key(<<"aws_session_token">>, Profile) of
        true ->
            aws_credentials:make_map(?MODULE,
                maps:get(<<"aws_access_key_id">>, Profile),
                maps:get(<<"aws_secret_access_key">>, Profile),
                maps:get(<<"aws_session_token">>, Profile));
        false ->
            aws_credentials:make_map(?MODULE,
                maps:get(<<"aws_access_key_id">>, Profile),
                maps:get(<<"aws_secret_access_key">>, Profile))
    end,
    CredsWithRegion = case Region of
        undefined -> Creds;
        _ -> maps:put(region, Region, Creds)
    end,
    {ok, CredsWithRegion, maps:get(<<"aws_expiration">>, Profile, infinity)}.

-spec desired_profile(aws_credentials_provider:options()) -> binary().
desired_profile(Options) ->
    case {os:getenv("AWS_PROFILE"), maps:get(profile, Options, undefined)} of
        {false, undefined} -> <<"default">>;
        {false, Profile} -> Profile;
        {AwsProfile, undefined} -> list_to_binary(AwsProfile);
        {_, Profile} -> Profile
    end.

-spec fetch_sso(map(), binary()) ->
        {ok, aws_credentials:credentials(), aws_credentials_provider:expiration()} |
        {error, any()}.
fetch_sso(Config, CacheKey) ->
    case get_sso_token(CacheKey) of
        {error, _} = Error -> Error;
        {ok, Token} ->
            Region = maps:get(<<"sso_region">>, Config),
            AccountId = maps:get(<<"sso_account_id">>, Config),
            RoleName = maps:get(<<"sso_role_name">>, Config),
            case fetch_role_credentials(Region, AccountId, RoleName, Token) of
                {ok, Creds} -> make_credentials(Creds, Config);
                {error, _} = Error -> Error
            end
    end.

-spec get_sso_token(binary()) -> {ok, binary()} | {error, any()}.
get_sso_token(CacheKey) ->
    case maybe_add_home("/.aws/sso/cache/") of
        {error, _} = Error -> Error;
        CachePath ->
            Hash = string:lowercase(binary:encode_hex(crypto:hash(sha, CacheKey))),
            TokenPath = CachePath ++ Hash ++ ".json",
            case file:read_file(TokenPath) of
                {error, Reason} -> {error, {sso_token_not_found, TokenPath, Reason}};
                {ok, Content} ->
                    TokenData = jsx:decode(Content),
                    {ok, maps:get(<<"accessToken">>, TokenData)}
            end
    end.

-spec fetch_role_credentials(binary(), binary(), binary(), binary()) ->
        {ok, map()} | {error, any()}.
fetch_role_credentials(Region, AccountId, RoleName, Token) ->
    Url = "https://portal.sso." ++ binary_to_list(Region) ++ ".amazonaws.com/federation/credentials"
          "?account_id=" ++ binary_to_list(AccountId) ++ "&role_name=" ++ binary_to_list(RoleName),
    Headers = [{"x-amz-sso_bearer_token", binary_to_list(Token)}],
    case aws_credentials_httpc:request(get, Url, Headers) of
        {ok, 200, Body, _} ->
            Result = jsx:decode(Body),
            RoleCreds = maps:get(<<"roleCredentials">>, Result),
            {ok, #{
                <<"aws_access_key_id">> => maps:get(<<"accessKeyId">>, RoleCreds),
                <<"aws_secret_access_key">> => maps:get(<<"secretAccessKey">>, RoleCreds),
                <<"aws_session_token">> => maps:get(<<"sessionToken">>, RoleCreds),
                <<"aws_expiration">> => maps:get(<<"expiration">>, RoleCreds)
            }};
        {ok, Code, Body, _} ->
            {error, {sso_api_error, Code, Body}};
        {error, Reason} ->
            {error, {sso_request_failed, Reason}}
    end.
