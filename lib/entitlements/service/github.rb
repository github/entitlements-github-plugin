# frozen_string_literal: true

require_relative "../config/retry"

require "faraday/net_http_persistent"
require "net/http"
require "octokit"
require "set"
require "uri"

module Entitlements
  class Service
    class GitHub
      include ::Contracts::Core
      C = ::Contracts

      # This is a limitation of the GitHub API
      MAX_GRAPHQL_RESULTS = 100
      MAX_GRAPHQL_PAGES = 100

      # Retries to smooth over transient network blips
      MAX_GRAPHQL_RETRIES = 3
      WAIT_BETWEEN_GRAPHQL_RETRIES = 1

      # Threads used to fetch REST pages in parallel
      REST_THREADS = 8

      attr_reader :addr, :org, :token, :ou, :ignore_not_found

      # Constructor.
      #
      # addr             - Base URL a GitHub Enterprise API (leave undefined to use dotcom)
      # org              - String with organization name
      # token            - Access token for GitHub API
      # ou               - Base OU for fudged DNs
      # ignore_not_found - Boolean to ignore not found errors
      #
      # Returns nothing.
      Contract C::KeywordArgs[
        addr: C::Maybe[String],
        org: String,
        token: String,
        ou: String,
        ignore_not_found: C::Maybe[C::Bool],
      ] => C::Any
      def initialize(addr: nil, org:, token:, ou:, ignore_not_found: false)
        # init the retry module
        Retry.setup!

        # Save some parameters for the connection but don't actually connect yet.
        @addr = addr
        @org = org
        @token = token
        @ou = ou
        @ignore_not_found = ignore_not_found

        # This is a global cache across all invocations of this object. GitHub membership
        # need to be obtained only one time per organization, but might be used multiple times.
        Entitlements.cache[:github_pending_members] ||= {}
        Entitlements.cache[:github_org_members] ||= {}
      end

      # Return the identifier, either the address specified or otherwise "github.com".
      #
      # Takes no arguments.
      #
      # Returns the address.
      Contract C::None => String
      def identifier
        @identifier ||= begin
          if addr.nil?
            "github.com"
          else
            u = URI(addr)
            u.host
          end
        end
      end

      # Read the members of an organization and return a Hash of users with their role.
      # This method does not need parameters because the underlying service already
      # has the organization available in an `org` method.
      #
      # Takes no parameters.
      #
      # Returns Hash of { "username" => "role" }.
      Contract C::None => C::HashOf[String => String]
      def org_members
        Entitlements.cache[:github_org_members][org_signature] ||= begin
          roles = Entitlements::Backend::GitHubOrg::ORGANIZATION_ROLES.invert

          # Some basic stats are helpful for debugging
          data, cache = members_and_roles_from_graphql_or_cache
          result = data.map { |username, role| [username, roles.fetch(role)] }.to_h
          admin_count = result.count { |_, role| role == "admin" }
          member_count = result.count { |_, role| role == "member" }
          Entitlements.logger.debug "Currently #{org} has #{admin_count} admin(s) and #{member_count} member(s)"

          { cache:, value: result }
        end

        Entitlements.cache[:github_org_members][org_signature][:value]
      end

      # Determine whether a username is an active member of the organization.
      #
      # username - GitHub username to look up.
      #
      # Returns true if the username is an active organization member.
      Contract String => C::Bool
      def org_member?(username)
        org_members
        entry = Entitlements.cache[:github_org_members].fetch(org_signature)
        entry[:normalized_members] ||= Set.new(entry[:value].keys)
        normalized_username = /[A-Z]/.match?(username) ? username.downcase : username
        entry[:normalized_members].include?(normalized_username)
      end

      # Returns true if the github instance is an enterprise server instance
      Contract C::None => C::Bool
      def enterprise?
        meta = Retryable.with_context(:default) do
          octokit.github_meta
        end

        meta.key? :installed_version
      end

      # Read the members of an organization who are in a "pending" role. These users should
      # not be re-invited or updated unless and until they have accepted the invitation.
      #
      # Takes no parameters.
      #
      # Returns Set of usernames.
      Contract C::None => C::SetOf[String]
      def pending_members
        Entitlements.cache[:github_pending_members][org_signature] ||= begin
          # ghes does not support org invites
          return Set.new if enterprise?
          pm = pending_members_from_graphql
          Entitlements.logger.debug "Currently #{org} has #{pm.size} pending member(s)"
          pm
        end
      end

      # Determine whether the most recent entry came from the predictive cache or an actual
      # call to the API.
      #
      # Takes no arguments.
      #
      # Returns true if it came from the cache, or false if it came from the API.
      Contract C::None => C::Bool
      def org_members_from_predictive_cache?
        org_members # Force this to be read if for some reason it has not been yet.
        Entitlements.cache[:github_org_members][org_signature][:cache] || false
      end

      # Invalidate the predictive cache for organization members, and if the prior knowledge
      # of that role was from the cache, re-read from the actual data source.
      #
      # Takes no arguments.
      #
      # Returns nothing.
      Contract C::None => nil
      def invalidate_org_members_predictive_cache
        # If the entry was not from the predictive cache in the first place, just return.
        # This really should not get called if that's the case, but regardless, we don't
        # want to pointlessly hit the API twice.
        return unless org_members_from_predictive_cache?

        # The entry did come from the predictive cache. Invalidate the entry, clear local
        # caches, and re-read the data from the API.
        Entitlements.logger.debug "Invalidating cache entries for cn=(admin|member),#{ou}"
        Entitlements::Data::Groups::Cached.invalidate("cn=admin,#{ou}")
        Entitlements::Data::Groups::Cached.invalidate("cn=member,#{ou}")
        Entitlements.cache[:github_org_members].delete(org_signature)
        org_members
        nil
      end

      private

      # Keep an already-materialized membership lookup synchronized after an addition or
      # role change without forcing it to be built.
      Contract String => nil
      def add_org_member_to_normalized_lookup(username)
        entry = Entitlements.cache[:github_org_members][org_signature]
        entry[:normalized_members].add(username.downcase) if entry&.key?(:normalized_members)
        nil
      end

      # Keep an already-materialized membership lookup synchronized after a removal without
      # forcing it to be built.
      Contract String => nil
      def remove_org_member_from_normalized_lookup(username)
        entry = Entitlements.cache[:github_org_members][org_signature]
        entry[:normalized_members].delete(username.downcase) if entry&.key?(:normalized_members)
        nil
      end

      # The octokit object is initialized the first time it's called.
      #
      # Takes no arguments.
      #
      # Returns an Octokit client object.
      Contract C::None => Octokit::Client
      def octokit
        @octokit ||= new_octokit(auto_paginate: true)
      end

      # Build a new octokit client.
      #
      # auto_paginate - Boolean to follow pagination automatically
      #
      # Returns an Octokit client object.
      Contract C::KeywordArgs[auto_paginate: C::Bool] => Octokit::Client
      def new_octokit(auto_paginate:)
        client = Octokit::Client.new(access_token: token)
        middleware = Octokit::Default.middleware.dup
        middleware.adapter :net_http_persistent
        client.middleware = middleware
        client.api_endpoint = addr if addr
        client.auto_paginate = auto_paginate
        client.per_page = 100
        Entitlements.logger.debug "Setting up GitHub API connection to #{client.api_endpoint}"
        client
      end

      # Get data from the predictive updates cache if it's available and valid, or else get it
      # from the API. This is a shim between readers and `members_and_roles_from_api`.
      #
      # Takes no parameters.
      #
      # Returns Hash of { "username" => "ROLE" } where "ROLE" is from GraphQL Enum.
      Contract C::None => [C::HashOf[String => String], C::Bool]
      def members_and_roles_from_graphql_or_cache
        admin_from_cache = Entitlements::Data::Groups::Cached.members("cn=admin,#{ou}")
        member_from_cache = Entitlements::Data::Groups::Cached.members("cn=member,#{ou}")

        # If we do not have *both* admins and members, we need to call the API
        return [members_and_roles_from_api, false] unless admin_from_cache && member_from_cache

        # Convert the Sets of strings into the expected hash structure.
        Entitlements.logger.debug "Loading organization members and roles for #{org} from cache"
        result = admin_from_cache.map { |uid| [uid, "ADMIN"] }.to_h
        result.merge! member_from_cache.map { |uid| [uid, "MEMBER"] }.to_h
        [result, true]
      end

      # Use GraphQL in GitHub Actions, where entitlements-caches can answer it, and REST elsewhere.
      # .ghe.com orgs are not served by entitlements-caches, so they always use REST.
      # Set ENTITLEMENTS_PARALLEL_ORG_MEMBERS to fetch REST pages in parallel.
      #
      # Takes no parameters.
      #
      # Returns Hash of { "username" => "ROLE" } where "ROLE" is from GraphQL Enum.
      Contract C::None => C::HashOf[String => String]
      def members_and_roles_from_api
        return members_and_roles_from_graphql if ENV["GITHUB_RUN_ID"] && !graphql_uri.host.end_with?(".ghe.com")
        return members_and_roles_from_rest_in_parallel if ENV["ENTITLEMENTS_PARALLEL_ORG_MEMBERS"]

        members_and_roles_from_rest
      end

      # Query GraphQL API to get a list of members and their roles.
      #
      # Takes no parameters.
      #
      # Returns Hash of { "username" => "ROLE" } where "ROLE" is from GraphQL Enum.
      Contract C::None => C::HashOf[String => String]
      def members_and_roles_from_graphql
        Entitlements.logger.debug "Loading organization members and roles for #{org}"

        cursor = nil
        result = {}
        sanity_counter = 0

        loop do
          sanity_counter += 1
          raise_if_too_many_pages(sanity_counter, "organization members of #{org}")
          first_str = cursor.nil? ? "first: #{max_graphql_results}" : "first: #{max_graphql_results}, after: \"#{cursor}\""
          query = "{
            organization(login: \"#{org}\") {
              membersWithRole(#{first_str}) {
                edges {
                  node {
                    login
                  }
                  role
                }
                pageInfo { endCursor }
              }
            }
          }".gsub(/\n\s+/, "\n")

          response = graphql_http_post(query)
          unless response[:code] == 200
            Entitlements.logger.fatal "Abort due to GraphQL failure on #{query.inspect}"
            raise "GraphQL query failure"
          end

          membersWithRole = response[:data].fetch("data").fetch("organization").fetch("membersWithRole")
          edges = membersWithRole.fetch("edges")
          break unless edges.any?

          edges.each do |edge|
            result[edge.fetch("node").fetch("login").downcase] = edge.fetch("role")
          end

          cursor = membersWithRole.fetch("pageInfo").fetch("endCursor")
          next if cursor && edges.size == max_graphql_results
          break
        end

        result
      end

      # Returns Hash of { "username" => "ROLE" } where "ROLE" is ADMIN or MEMBER
      Contract C::None => C::HashOf[String => String]
      def members_and_roles_from_rest
        Entitlements.logger.debug "Loading organization members and roles for #{org}"
        result = {}

        # fetch all the admin members from the org
        admin_members = Retryable.with_context(:default) do
          octokit.organization_members(org, { role: "admin" })
        end

        # fetch all the regular members from the org
        regular_members = Retryable.with_context(:default) do
          octokit.organization_members(org, { role: "member" })
        end

        admin_members.each do |member|
          result[member[:login].downcase] = "ADMIN"
        end

        regular_members.each do |member|
          result[member[:login].downcase] = "MEMBER"
        end

        result
      end

      # Same as members_and_roles_from_rest, but fetches pages in parallel.
      #
      # Takes no parameters.
      #
      # Returns Hash of { "username" => "ROLE" } where "ROLE" is ADMIN or MEMBER
      Contract C::None => C::HashOf[String => String]
      def members_and_roles_from_rest_in_parallel
        Entitlements.logger.debug "Loading organization members and roles for #{org} in parallel"
        result = {}

        organization_members_in_parallel("admin").each do |member|
          result[member[:login].downcase] = "ADMIN"
        end

        organization_members_in_parallel("member").each do |member|
          result[member[:login].downcase] = "MEMBER"
        end

        result
      end

      # Fetch all organization members for a role, fetching pages in parallel.
      #
      # role - String with the role ("admin" or "member")
      #
      # Returns Array of member resources.
      Contract String => C::ArrayOf[C::Any]
      def organization_members_in_parallel(role)
        rest_pages_in_parallel(->(client, options) { client.organization_members(org, { role:, **options }) })
      end

      # Fetch the first page of a paginated REST list, then the remaining pages
      # using up to REST_THREADS threads.
      #
      # fetch_page - Proc called with an Octokit client and a Hash of options, returning the response
      #
      # Returns Array of resources.
      Contract Proc => C::ArrayOf[C::Any]
      def rest_pages_in_parallel(fetch_page)
        client = new_octokit(auto_paginate: false)
        first_page = Retryable.with_context(:default) do
          fetch_page.call(client, { page: 1 })
        end

        rels = client.last_response.rels
        # GitHub can omit rel="last", so fall back to fetching one page at a time.
        if rels[:next] && !rels[:last]
          return Retryable.with_context(:default) do
            fetch_page.call(octokit, {})
          end
        end

        last_page = rels[:last] ? URI.decode_www_form(URI(rels[:last].href).query).to_h.fetch("page").to_i : 1
        pages = Queue.new
        (2..last_page).each { |page| pages << page }
        pages.close

        threads = Array.new([REST_THREADS, last_page - 1].min) do
          Thread.new do
            Thread.current.report_on_exception = false
            thread_client = new_octokit(auto_paginate: false)
            responses = {}
            while (page = pages.pop)
              responses[page] = Retryable.with_context(:default) do
                fetch_page.call(thread_client, { page: })
              end
            end
            responses
          rescue StandardError
            # Stop the other threads from fetching more pages.
            pages.clear
            raise
          end
        end

        # Threads pick up pages in any order, so put the pages back in order.
        responses = threads.map(&:value).reduce({}, :merge)
        first_page + responses.sort.flat_map { |_page, resources| resources }
      end

      # Query GraphQL API to get a list of pending members for the organization.
      #
      # Takes no parameters.
      #
      # Returns Set of usernames.
      def pending_members_from_graphql
        # Since pending members is really a state and not an entitlement, this code does
        # not attempt to use a predictive cache. When this is invoked, it contacts the API.

        cursor = nil
        result = Set.new
        sanity_counter = 0

        loop do
          sanity_counter += 1
          raise_if_too_many_pages(sanity_counter, "pending members of #{org}")
          first_str = cursor.nil? ? "first: #{max_graphql_results}" : "first: #{max_graphql_results}, after: \"#{cursor}\""
          query = "{
            organization(login: \"#{org}\") {
              pendingMembers(#{first_str}) {
                edges {
                  node {
                    login
                  }
                }
                pageInfo { endCursor }
              }
            }
          }".gsub(/\n\s+/, "\n")

          response = graphql_http_post(query)
          unless response[:code] == 200
            Entitlements.logger.fatal "Abort due to GraphQL failure on #{query.inspect}"
            raise "GraphQL query failure"
          end

          pendingMembers = response[:data].fetch("data").fetch("organization").fetch("pendingMembers")
          edges = pendingMembers.fetch("edges")
          break unless edges.any?

          edges.each do |edge|
            result.add(edge.fetch("node").fetch("login").downcase)
          end

          cursor = pendingMembers.fetch("pageInfo").fetch("endCursor")
          next if cursor && edges.size == max_graphql_results
          break
        end

        result
      end

      # Helper method: Do the HTTP POST to the GitHub API for GraphQL. This has a retry which is
      # intended to avoid a failure due to a network blip.
      #
      # query - String with the data to be posted.
      #
      # Returns { code: <Integer>, data: <response data structure> }
      Contract String => { code: Integer, data: C::Or[nil, Hash] }
      def graphql_http_post(query)
        1.upto(MAX_GRAPHQL_RETRIES) do |try_number|
          result = graphql_http_post_real(query)
          if !graphql_result_retryable?(result)
            return result
          elsif try_number >= MAX_GRAPHQL_RETRIES
            Entitlements.logger.error "Query still failing after #{MAX_GRAPHQL_RETRIES} tries (last code: #{result[:code]}). Giving up."
            return result
          else
            Entitlements.logger.warn "GraphQL failed on try #{try_number} of #{MAX_GRAPHQL_RETRIES}. Will retry."
            sleep WAIT_BETWEEN_GRAPHQL_RETRIES * (2**(try_number - 1))
          end
        end
      end

      # Helper: determine whether a result hash from `graphql_http_post_real` represents
      # a transient failure that the retry wrapper will retry. Used by the wrapper itself
      # and to decide log severity inside `graphql_http_post_real`.
      #
      # result - Hash returned by `graphql_http_post_real`.
      #
      # Returns true if the result is retryable (HTTP 5xx or synthetic 5xx), false otherwise.
      Contract ({ code: Integer, data: C::Or[nil, Hash] }) => C::Bool
      def graphql_result_retryable?(result)
        result[:code] >= 500
      end

      # Helper method: Do the HTTP POST to the GitHub API for GraphQL.
      #
      # query - String with the data to be posted.
      #
      # Returns { code: <Integer>, data: <response data structure> }
      Contract String => { code: Integer, data: C::Or[nil, Hash] }
      def graphql_http_post_real(query)
        uri = graphql_uri

        request = Net::HTTP::Post.new(uri)
        request.add_field("Authorization", "bearer #{token}")
        request.add_field("Content-Type", "application/json")
        # Lets a proxy such as entitlements-caches tie each request to a CI run.
        request.add_field("X-Entitlements-Run-Id", ENV["GITHUB_RUN_ID"]) if ENV["GITHUB_RUN_ID"]
        request.body = JSON.generate("query" => query)

        begin
          response = graphql_http.request(request)

          if response.code != "200"
            # The retry wrapper retries on 5xx, so log those at WARN to avoid misleading
            # the operator with an ERROR for a transient failure that we recover from.
            # Terminal non-2xx responses (4xx) stay at ERROR.
            msg = "POST to #{uri} returned HTTP Code #{response.code} and Body: #{response.body}"
            response.code.start_with?("5") ? Entitlements.logger.warn(msg) : Entitlements.logger.error(msg)
            return { code: response.code.to_i, data: { "body" => response.body } }
          end

          data = JSON.parse(response.body)
          if data.key?("errors")
            # Synthesized 500 below triggers a retry, so log at WARN. Note: some GraphQL
            # `errors` are permanent (bad query, auth, schema). The retry wrapper's final
            # "Giving up" ERROR will surface persistent cases.
            Entitlements.logger.warn "Errors reported: #{data['errors'].inspect}"
            return { code: 500, data: }
          end

          { code: response.code.to_i, data: }

        rescue Net::ReadTimeout => e
          # Defend against network blips, those can be safely retried via the
          # synthesized 500 below, so log at WARN.
          reset_graphql_http
          Entitlements.logger.warn "#{e.class} #{e.message}"
          { code: 500, data: nil }
        rescue JSON::ParserError => e
          # JSON parse errors mean the API returned something we can't interpret. The
          # synthesized 500 below triggers a retry, but the cause is more likely a real
          # protocol/server problem than a transient network blip, so log at ERROR.
          Entitlements.logger.error "#{e.class} #{e.message}: #{response.body.inspect}"
          { code: 500, data: { "body" => response.body } }
        rescue => e
          # Catch-all for any unexpected exception (network blip OR local code bug).
          # We retry below via the synthesized 500, but log at ERROR because this
          # branch can mask programming errors that operators must see.
          reset_graphql_http
          Entitlements.logger.error "Caught #{e.class} POSTing to #{uri}: #{e.message}"
          { code: 500, data: nil }
        end
      end

      # Return the URI used for GraphQL requests.
      Contract C::None => URI::Generic
      def graphql_uri
        @graphql_uri ||= URI.parse(File.join(octokit.api_endpoint, "graphql"))
      end

      # Return a started HTTP connection that can be reused across GraphQL requests.
      Contract C::None => Net::HTTP
      def graphql_http
        @graphql_http ||= begin
          uri = graphql_uri
          http = Net::HTTP.new(uri.host, uri.port)
          http.use_ssl = uri.scheme == "https"
          http.start
          http
        end
      end

      # Discard a failed GraphQL connection so the retry wrapper creates a new one.
      Contract C::None => nil
      def reset_graphql_http
        http, @graphql_http = @graphql_http, nil
        http.finish if http&.started?
        nil
      rescue IOError, SystemCallError => e
        Entitlements.logger.warn "Failed to close GraphQL connection: #{e.message}"
        nil
      end

      # Create a unique signature for this GitHub instance to identify it in a global cache.
      #
      # Takes no arguments.
      #
      # Returns a String.
      Contract C::None => String
      def org_signature
        [addr || "", org].join("|")
      end

      # Get the maximum GraphQL results. This is a method that just returns the constant
      # but this way it can be overridden in tests.
      #
      # Takes no arguments.
      #
      # Returns an Integer.
      # :nocov:
      Contract C::None => Integer
      def max_graphql_results
        MAX_GRAPHQL_RESULTS
      end
      # :nocov:

      # Helper method: Determine the maximum number of pages to read from a paginated
      # GraphQL query. Stubbed in tests.
      #
      # Takes no arguments.
      #
      # Returns an Integer.
      # :nocov:
      Contract C::None => Integer
      def max_graphql_pages
        MAX_GRAPHQL_PAGES
      end
      # :nocov:

      # Helper method: Raise rather than return a truncated result when a paginated
      # GraphQL query needs more pages than allowed. A partial list of members would
      # cause entitlements to skip removals for anyone not returned.
      #
      # page - Integer number of the page about to be requested.
      # what - String describing what is being read, for the error message.
      #
      # Returns nothing.
      Contract Integer, String => nil
      def raise_if_too_many_pages(page, what)
        return if page <= max_graphql_pages

        Entitlements.logger.fatal "Abort reading #{what}: more than #{max_graphql_pages} pages of results"
        raise "GraphQL pagination limit exceeded"
      end
    end
  end
end
