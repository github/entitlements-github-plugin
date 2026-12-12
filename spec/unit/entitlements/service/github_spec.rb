# frozen_string_literal: true
require_relative "../../spec_helper"
require "ostruct"

describe Entitlements::Service::GitHub do
  let(:subject) do
    described_class.new(
      addr: "https://github.fake/api/v3",
      org: "kittensinc",
      token: "GoPackGo",
      ou: "ou=kittensinc,ou=GitHub,dc=github,dc=fake",
      ignore_not_found: false
    )
  end

  describe "#identifier" do
    it "returns 'github.com' when address is not specified" do
      subject = described_class.new(
        org: "kittensinc",
        token: "GoPackGo",
        ou: "ou=kittensinc,ou=GitHub,dc=github,dc=fake",
        ignore_not_found: false
      )
      expect(subject.identifier).to eq("github.com")
    end

    it "returns the host part of the URL when address is specified" do
      expect(subject.identifier).to eq("github.fake")
    end
  end

  describe "#octokit" do
    it "uses persistent HTTP connections" do
      client = subject.send(:octokit)

      expect(client.middleware.adapter.klass).to eq(Faraday::Adapter::NetHttpPersistent)
      expect(subject.send(:octokit)).to equal(client)
    end
  end

  describe "#org_members" do
    let(:members_and_roles) do
      {
        "alice"   => "MEMBER",
        "bob"     => "ADMIN",
        "charles" => "MEMBER",
        "david"   => "MEMBER"
      }
    end

    it "converts Enum to Entitlements key" do
      expect(subject).to receive(:members_and_roles_from_api).and_return(members_and_roles)
      expect(subject.org_members).to eq(
                                       "alice" => "member", "bob" => "admin", "charles" => "member", "david" => "member"
                                     )
    end
  end

  describe "#org_member?" do
    let(:members_and_roles) do
      {
        "alice" => "MEMBER",
        "bob"   => "ADMIN"
      }
    end

    before do
      allow(subject).to receive(:members_and_roles_from_rest).and_return(members_and_roles)
    end

    it "performs case-insensitive lookups" do
      expect(subject.org_member?("ALIce")).to eq(true)
      expect(subject.org_member?("charles")).to eq(false)
    end

    it "reuses the normalized membership set" do
      expect(subject.org_member?("alice")).to eq(true)
      normalized_members = Entitlements.cache[:github_org_members]["https://github.fake/api/v3|kittensinc"][:normalized_members]
      expect(subject.org_member?("bob")).to eq(true)
      expect(Entitlements.cache[:github_org_members]["https://github.fake/api/v3|kittensinc"][:normalized_members]).to equal(normalized_members)
    end

    it "shares the normalized membership set between services for the same organization signature" do
      other = described_class.new(
        addr: "https://github.fake/api/v3",
        org: "kittensinc",
        token: "DifferentToken",
        ou: "ou=kittensinc,ou=GitHub,dc=github,dc=fake",
        ignore_not_found: false
      )

      expect(subject.org_member?("alice")).to eq(true)
      normalized_members = Entitlements.cache[:github_org_members]["https://github.fake/api/v3|kittensinc"][:normalized_members]
      expect(other.org_member?("bob")).to eq(true)
      expect(Entitlements.cache[:github_org_members]["https://github.fake/api/v3|kittensinc"][:normalized_members]).to equal(normalized_members)
    end

    it "isolates normalized membership sets by organization and GitHub instance" do
      other_org = described_class.new(
        addr: "https://github.fake/api/v3",
        org: "puppiesinc",
        token: "GoPackGo",
        ou: "ou=puppiesinc,ou=GitHub,dc=github,dc=fake",
        ignore_not_found: false
      )
      other_instance = described_class.new(
        addr: "https://github.example/api/v3",
        org: "kittensinc",
        token: "GoPackGo",
        ou: "ou=kittensinc,ou=GitHub,dc=github,dc=example",
        ignore_not_found: false
      )
      allow(other_org).to receive(:members_and_roles_from_rest).and_return("charles" => "MEMBER")
      allow(other_instance).to receive(:members_and_roles_from_rest).and_return("david" => "MEMBER")

      expect(subject.org_member?("alice")).to eq(true)
      expect(other_org.org_member?("alice")).to eq(false)
      expect(other_org.org_member?("charles")).to eq(true)
      expect(other_instance.org_member?("alice")).to eq(false)
      expect(other_instance.org_member?("david")).to eq(true)
    end
  end

  describe "#enterprise?" do
    it "returns false if an instance is not enterprise" do
      stub_request(:get, "https://github.fake/api/v3/meta").
        to_return({
                    body: JSON.dump({ verifiable_password_authentication: true }),
                    headers: {
                      content_type: "application/json; charset=utf-8"
                    }
                  })

      expect(subject.enterprise?).to eq(false)
    end

    it "returns true if an instance is enterprise" do
      stub_request(:get, "https://github.fake/api/v3/meta").
        to_return({
                    body: JSON.dump({ installed_version: "1.0" }),
                    headers: {
                      content_type: "application/json; charset=utf-8"
                    }
                  })
      expect(subject.enterprise?).to eq(true)
    end
  end

  describe "#pending_members" do
    let(:user_set) { Set.new(%w[bob tom blackmanx]) }

    it "logs a message and then returns the result from pending_members_from_graphql" do
      expect(subject).to receive(:enterprise?).and_return(false)
      expect(subject).to receive(:pending_members_from_graphql).and_return(user_set)
      expect(subject.pending_members).to eq(user_set)
    end
  end

  describe "#org_members_from_predictive_cache?" do
    let(:admin_dn) { "cn=admin,ou=kittensinc,ou=GitHub,dc=github,dc=fake" }
    let(:member_dn) { "cn=member,ou=kittensinc,ou=GitHub,dc=github,dc=fake" }
    let(:admins) { Set.new(%w[monalisa]) }
    let(:members) { Set.new(%w[ocicat blackmanx toyger]) }
    let(:answer) { { "monalisa" => "ADMIN", "ocicat" => "MEMBER", "blackmanx" => "MEMBER", "toyger" => "MEMBER" } }

    context "when not in the cache" do
      it "returns false" do
        cache[:predictive_state] = { by_dn: { admin_dn => { members: admins, metadata: nil } }, invalid: Set.new }

        expect(subject).to receive(:members_and_roles_from_api).and_return(answer)

        expect(subject.org_members_from_predictive_cache?).to eq(false)
      end
    end

    context "when sourced from the cache" do
      it "returns true" do
        cache[:predictive_state] = { by_dn: { admin_dn => { members: admins, metadata: nil }, member_dn => { members:, metadata: nil } }, invalid: Set.new }

        expect(subject).not_to receive(:members_and_roles_from_api)

        expect(subject.org_members_from_predictive_cache?).to eq(true)
      end
    end
  end

  describe "#invalidate_org_members_predictive_cache" do
    let(:admin_dn) { "cn=admin,ou=kittensinc,ou=GitHub,dc=github,dc=fake" }
    let(:member_dn) { "cn=member,ou=kittensinc,ou=GitHub,dc=github,dc=fake" }
    let(:admins) { Set.new(%w[monalisa]) }
    let(:members) { Set.new(%w[ocicat blackmanx toyger]) }
    let(:answer) { { "monalisa" => "ADMIN", "ocicat" => "MEMBER", "blackmanx" => "MEMBER", "toyger" => "MEMBER" } }

    it "invaliates the cache" do
      cache[:predictive_state] = { by_dn: { admin_dn => { members: admins, metadata: nil }, member_dn => { members:, metadata: nil } }, invalid: Set.new }

      # First load should read from the cache.
      expect(subject.org_members).to eq(answer.map { |k, v| [k, v.downcase] }.to_h)
      expect(subject.org_member?("monalisa")).to eq(true)
      normalized_members = Entitlements.cache[:github_org_members]["https://github.fake/api/v3|kittensinc"][:normalized_members]

      # Invalidating cache should force a re-read.
      answer_2 = answer.dup
      answer_2["ragamuffin"] = "ADMIN"

      expect(subject).to receive(:members_and_roles_from_api).and_return(answer_2)
      expect(logger).to receive(:debug).with("Invalidating cache entries for cn=(admin|member),ou=kittensinc,ou=GitHub,dc=github,dc=fake")
      expect(logger).to receive(:debug).with("members(cn=admin,ou=kittensinc,ou=GitHub,dc=github,dc=fake): DN has been marked invalid in cache")
      expect(logger).to receive(:debug).with("members(cn=member,ou=kittensinc,ou=GitHub,dc=github,dc=fake): DN has been marked invalid in cache")
      expect(logger).to receive(:debug).with("Currently kittensinc has 2 admin(s) and 3 member(s)")
      subject.invalidate_org_members_predictive_cache

      # Check that the re-read has occurred and the correct result is achieved.
      expect(subject).not_to receive(:members_and_roles_from_api) # Should already be in object's cache
      expect(subject.org_members).to eq(answer_2.map { |k, v| [k, v.downcase] }.to_h)
      expect(subject.org_member?("ragamuffin")).to eq(true)
      expect(Entitlements.cache[:github_org_members]["https://github.fake/api/v3|kittensinc"][:normalized_members]).not_to equal(normalized_members)
    end
  end

  describe "#members_and_roles_from_graphql_or_cache" do
    let(:admin_dn) { "cn=admin,ou=kittensinc,ou=GitHub,dc=github,dc=fake" }
    let(:member_dn) { "cn=member,ou=kittensinc,ou=GitHub,dc=github,dc=fake" }
    let(:admins) { Set.new(%w[monalisa]) }
    let(:members) { Set.new(%w[ocicat blackmanx toyger]) }
    let(:answer) { { "monalisa" => "ADMIN", "ocicat" => "MEMBER", "blackmanx" => "MEMBER", "toyger" => "MEMBER" } }

    context "with data available from cache" do
      it "logs and returns data from cache" do
        cache[:predictive_state] = { by_dn: { admin_dn => { members: Set.new(admins), metadata: nil }, member_dn => { members: Set.new(members), metadata: nil } }, invalid: Set.new }

        expect(subject).not_to receive(:members_and_roles_from_api)
        expect(logger).to receive(:debug).with("Loading organization members and roles for kittensinc from cache")

        result = subject.send(:members_and_roles_from_graphql_or_cache)
        expect(result).to eq([answer, true])
      end
    end

    context "with data in cache invalid" do
      it "calls members_and_roles_from_api" do
        cache[:predictive_state] = { by_dn: {}, invalid: Set.new }

        expect(logger).to receive(:debug).with("members(#{admin_dn}): DN does not exist in cache")
        expect(logger).to receive(:debug).with("members(#{member_dn}): DN does not exist in cache")
        expect(subject).to receive(:members_and_roles_from_api).and_return(answer)

        result = subject.send(:members_and_roles_from_graphql_or_cache)
        expect(result).to eq([answer, false])
      end
    end
  end

  describe "#members_and_roles_from_api" do
    let(:answer) { { "monalisa" => "ADMIN" } }

    it "uses GraphQL when GITHUB_RUN_ID is set" do
      stub_const("ENV", ENV.to_h.merge("GITHUB_RUN_ID" => "12345"))
      expect(subject).to receive(:members_and_roles_from_graphql).and_return(answer)
      expect(subject).not_to receive(:members_and_roles_from_rest)
      expect(subject.send(:members_and_roles_from_api)).to eq(answer)
    end

    it "uses REST when GITHUB_RUN_ID is not set" do
      stub_const("ENV", ENV.to_h.except("GITHUB_RUN_ID", "ENTITLEMENTS_PARALLEL_ORG_MEMBERS"))
      expect(subject).to receive(:members_and_roles_from_rest).and_return(answer)
      expect(subject).not_to receive(:members_and_roles_from_graphql)
      expect(subject.send(:members_and_roles_from_api)).to eq(answer)
    end

    it "uses REST for a .ghe.com org when GITHUB_RUN_ID is set" do
      stub_const("ENV", ENV.to_h.merge("GITHUB_RUN_ID" => "12345").except("ENTITLEMENTS_PARALLEL_ORG_MEMBERS"))
      ghe_com = described_class.new(
        addr: "https://api.kittensinc.ghe.com",
        org: "kittensinc",
        token: "GoPackGo",
        ou: "ou=kittensinc,ou=GitHub,dc=github,dc=fake"
      )
      expect(ghe_com).to receive(:members_and_roles_from_rest).and_return(answer)
      expect(ghe_com).not_to receive(:members_and_roles_from_graphql)
      expect(ghe_com.send(:members_and_roles_from_api)).to eq(answer)
    end

    it "uses parallel REST when ENTITLEMENTS_PARALLEL_ORG_MEMBERS is set" do
      stub_const("ENV", ENV.to_h.except("GITHUB_RUN_ID").merge("ENTITLEMENTS_PARALLEL_ORG_MEMBERS" => "1"))
      expect(subject).to receive(:members_and_roles_from_rest_in_parallel).and_return(answer)
      expect(subject).not_to receive(:members_and_roles_from_rest)
      expect(subject.send(:members_and_roles_from_api)).to eq(answer)
    end
  end

  describe "#members_and_roles_from_rest_in_parallel" do
    let(:members_url) { "https://github.fake/api/v3/orgs/kittensinc/members" }

    def stub_members_page(role, page, logins, last_page: nil)
      headers = { "Content-Type" => "application/json" }
      headers["Link"] = "<#{members_url}?page=#{last_page}&per_page=100&role=#{role}>; rel=\"last\"" if last_page
      stub_request(:get, members_url).
        with(query: { "role" => role, "page" => page.to_s, "per_page" => "100" }).
        to_return(status: 200, headers:, body: JSON.generate(logins.map { |login| { login: } }))
    end

    it "fetches all pages and returns the expected hash" do
      stub_members_page("admin", 1, %w[Monalisa])
      stub_members_page("member", 1, %w[ocicat blackmanx], last_page: 10)
      (2..10).each { |page| stub_members_page("member", page, ["cat#{page}"]) }

      result = subject.send(:members_and_roles_from_rest_in_parallel)
      expected = { "monalisa" => "ADMIN", "ocicat" => "MEMBER", "blackmanx" => "MEMBER" }
      (2..10).each { |page| expected["cat#{page}"] = "MEMBER" }
      expect(result).to eq(expected)
    end

    it "uses at most REST_THREADS threads" do
      stub_members_page("admin", 1, [])
      stub_members_page("member", 1, %w[ocicat], last_page: 20)
      (2..20).each { |page| stub_members_page("member", page, ["cat#{page}"]) }

      expect(Thread).to receive(:new).exactly(described_class::REST_THREADS).times.and_call_original
      result = subject.send(:members_and_roles_from_rest_in_parallel)
      expect(result.size).to eq(20)
    end

    it "returns an empty hash for an empty organization" do
      stub_members_page("admin", 1, [])
      stub_members_page("member", 1, [])

      expect(Thread).not_to receive(:new)
      expect(subject.send(:members_and_roles_from_rest_in_parallel)).to eq({})
    end

    it "raises if a page keeps failing" do
      stub_members_page("admin", 1, [])
      stub_members_page("member", 1, %w[ocicat], last_page: 2)
      stub_request(:get, members_url).
        with(query: { "role" => "member", "page" => "2", "per_page" => "100" }).
        to_return(status: 403, headers: { "Content-Type" => "application/json" }, body: JSON.generate(message: "You have exceeded a secondary rate limit."))

      expect { subject.send(:members_and_roles_from_rest_in_parallel) }.to raise_error(Octokit::TooManyRequests)
    end

    it "stops fetching pages after a page fails" do
      stub_members_page("admin", 1, [])
      stub_members_page("member", 1, %w[ocicat], last_page: 20)
      stub_request(:get, members_url).
        with(query: hash_including("role" => "member")).
        to_return(status: 403, headers: { "Content-Type" => "application/json" }, body: JSON.generate(message: "You have exceeded a secondary rate limit."))
      stub_members_page("member", 1, %w[ocicat], last_page: 20)

      queue = nil
      allow(Queue).to receive(:new).and_wrap_original { |m| queue = m.call }

      expect { subject.send(:members_and_roles_from_rest_in_parallel) }.to raise_error(Octokit::TooManyRequests)
      expect(queue).to be_empty
    end

    it "falls back to sequential pagination when rel=last is missing" do
      stub_members_page("admin", 1, [])
      stub_request(:get, members_url).
        with(query: { "role" => "member", "page" => "1", "per_page" => "100" }).
        to_return(status: 200, headers: { "Content-Type" => "application/json", "Link" => "<#{members_url}?page=2&per_page=100&role=member>; rel=\"next\"" }, body: JSON.generate([{ login: "ocicat" }]))
      stub_request(:get, members_url).
        with(query: { "role" => "member", "per_page" => "100" }).
        to_return(status: 200, headers: { "Content-Type" => "application/json", "Link" => "<#{members_url}?page=2&per_page=100&role=member>; rel=\"next\"" }, body: JSON.generate([{ login: "ocicat" }]))
      stub_members_page("member", 2, %w[blackmanx])

      expect(Thread).not_to receive(:new)
      expect(subject.send(:members_and_roles_from_rest_in_parallel)).to eq({ "ocicat" => "MEMBER", "blackmanx" => "MEMBER" })
    end
  end

  describe "#members_and_roles_from_graphql" do
    context "happy path" do
      it "returns the expected hash" do
        allow(subject).to receive(:max_graphql_results).and_return(3)

        stub_request(:post, "https://github.fake/api/v3/graphql").
          with(body: /\(first: 3\)/).
          to_return(status: 200, body: File.read(fixture("graphql-output/organization-members-page1.json")))

        stub_request(:post, "https://github.fake/api/v3/graphql").
          with(body: /\(first: 3, after: \\"Y3Vyc29yOnYyOpEG\\"\)/).
          to_return(status: 200, body: File.read(fixture("graphql-output/organization-members-page2.json")))

        stub_request(:post, "https://github.fake/api/v3/graphql").
          with(body: /\(first: 3, after: \\"Y3Vyc29yOnYyOpEJ\\"\)/).
          to_return(status: 200, body: File.read(fixture("graphql-output/organization-members-page3.json")))

        stub_request(:post, "https://github.fake/api/v3/graphql").
          with(body: /\(first: 3, after: \\"Y3Vyc29yOnYyOpEM\\"\)/).
          to_return(status: 200, body: File.read(fixture("graphql-output/organization-members-page4.json")))

        result = subject.send(:members_and_roles_from_graphql)
        expect(result).to eq({ "ocicat" => "MEMBER", "blackmanx" => "MEMBER", "toyger" => "MEMBER", "highlander" => "MEMBER", "russianblue" => "MEMBER", "ragamuffin" => "MEMBER", "monalisa" => "ADMIN", "peterbald" => "MEMBER", "mainecoon" => "MEMBER", "laperm" => "MEMBER" })
      end
    end

    context "sad path" do
      it "raises" do
        stub_request(:post, "https://github.fake/api/v3/graphql").to_return(status: 404)
        expect(logger).to receive(:fatal).with(/Abort due to GraphQL failure on /)
        expect { subject.send(:members_and_roles_from_graphql) }.to raise_error(/GraphQL query failure/)
      end
    end

    context "more pages than allowed" do
      it "raises instead of returning a partial result" do
        allow(subject).to receive(:max_graphql_results).and_return(3)
        allow(subject).to receive(:max_graphql_pages).and_return(1)

        stub_request(:post, "https://github.fake/api/v3/graphql").
          with(body: /\(first: 3\)/).
          to_return(status: 200, body: File.read(fixture("graphql-output/organization-members-page1.json")))

        expect(logger).to receive(:fatal).with("Abort reading organization members of kittensinc: more than 1 pages of results")
        expect { subject.send(:members_and_roles_from_graphql) }.to raise_error("GraphQL pagination limit exceeded")
      end
    end
  end

  describe "#members_and_roles_from_rest" do
    context "happy path" do
      let(:members) { %w[ocicat blackmanx toyger highlander russianblue ragamuffin peterbald mainecoon laperm] }
      let(:admins) { %w[monalisa] }
      let(:octokit) { instance_double(Octokit::Client) }

      it "returns the expected hash" do
        expect(subject).to receive(:octokit).and_return(octokit).twice
        expect(octokit).to receive(:organization_members).with("kittensinc", { role: "admin" }).and_return(admins.map { |login| { login: } })
        expect(octokit).to receive(:organization_members).with("kittensinc", { role: "member" }).and_return(members.map { |login| { login: } })

        result = subject.send(:members_and_roles_from_rest)
        expect(result).to eq({ "ocicat" => "MEMBER", "blackmanx" => "MEMBER", "toyger" => "MEMBER", "highlander" => "MEMBER", "russianblue" => "MEMBER", "ragamuffin" => "MEMBER", "monalisa" => "ADMIN", "peterbald" => "MEMBER", "mainecoon" => "MEMBER", "laperm" => "MEMBER" })
      end
    end

    context "when there are no admins" do
      let(:members) { %w[ocicat blackmanx] }
      let(:octokit) { instance_double(Octokit::Client) }
      it "returns only members" do
        expect(subject).to receive(:octokit).and_return(octokit).twice
        expect(octokit).to receive(:organization_members).with("kittensinc", { role: "admin" }).and_return([])
        expect(octokit).to receive(:organization_members).with("kittensinc", { role: "member" }).and_return(members.map { |login| { login: } })
        result = subject.send(:members_and_roles_from_rest)
        expect(result).to eq({ "ocicat" => "MEMBER", "blackmanx" => "MEMBER" })
      end
    end

    context "when there are no members" do
      let(:admins) { %w[monalisa] }
      let(:octokit) { instance_double(Octokit::Client) }
      it "returns only admins" do
        expect(subject).to receive(:octokit).and_return(octokit).twice
        expect(octokit).to receive(:organization_members).with("kittensinc", { role: "admin" }).and_return(admins.map { |login| { login: } })
        expect(octokit).to receive(:organization_members).with("kittensinc", { role: "member" }).and_return([])
        result = subject.send(:members_and_roles_from_rest)
        expect(result).to eq({ "monalisa" => "ADMIN" })
      end
    end

    context "when usernames have different cases" do
      let(:admins) { ["Monalisa"] }
      let(:members) { ["OCICAT", "BlackManx"] }
      let(:octokit) { instance_double(Octokit::Client) }
      it "downcases all usernames" do
        expect(subject).to receive(:octokit).and_return(octokit).twice
        expect(octokit).to receive(:organization_members).with("kittensinc", { role: "admin" }).and_return(admins.map { |login| { login: } })
        expect(octokit).to receive(:organization_members).with("kittensinc", { role: "member" }).and_return(members.map { |login| { login: } })
        result = subject.send(:members_and_roles_from_rest)
        expect(result).to eq({ "monalisa" => "ADMIN", "ocicat" => "MEMBER", "blackmanx" => "MEMBER" })
      end
    end

    context "when organization is empty" do
      let(:octokit) { instance_double(Octokit::Client) }
      it "returns an empty hash" do
        expect(subject).to receive(:octokit).and_return(octokit).twice
        expect(octokit).to receive(:organization_members).with("kittensinc", { role: "admin" }).and_return([])
        expect(octokit).to receive(:organization_members).with("kittensinc", { role: "member" }).and_return([])
        result = subject.send(:members_and_roles_from_rest)
        expect(result).to eq({})
      end
    end
  end

  describe "#pending_members_from_graphql" do
    context "happy path" do
      it "returns the expected hash" do
        allow(subject).to receive(:max_graphql_results).and_return(3)

        stub_request(:post, "https://github.fake/api/v3/graphql").
          with(body: /\(first: 3\)/).
          to_return(status: 200, body: File.read(fixture("graphql-output/pending-members-page1.json")))

        stub_request(:post, "https://github.fake/api/v3/graphql").
          with(body: /\(first: 3, after: \\"Y3Vyc29yOnYyOpEG\\"\)/).
          to_return(status: 200, body: File.read(fixture("graphql-output/pending-members-page2.json")))

        stub_request(:post, "https://github.fake/api/v3/graphql").
          with(body: /\(first: 3, after: \\"Y3Vyc29yOnYyOpEJ\\"\)/).
          to_return(status: 200, body: File.read(fixture("graphql-output/pending-members-page3.json")))

        stub_request(:post, "https://github.fake/api/v3/graphql").
          with(body: /\(first: 3, after: \\"Y3Vyc29yOnYyOpEM\\"\)/).
          to_return(status: 200, body: File.read(fixture("graphql-output/pending-members-page4.json")))

        result = subject.send(:pending_members_from_graphql)
        expect(result).to eq(Set.new(%w[alice bob charles david edward frank george harriet ingrid blackmanx]))
      end
    end

    context "sad path" do
      it "raises" do
        stub_request(:post, "https://github.fake/api/v3/graphql").to_return(status: 404)
        expect(logger).to receive(:fatal).with(/Abort due to GraphQL failure on /)
        expect { subject.send(:pending_members_from_graphql) }.to raise_error(/GraphQL query failure/)
      end
    end

    context "more pages than allowed" do
      it "raises instead of returning a partial result" do
        allow(subject).to receive(:max_graphql_results).and_return(3)
        allow(subject).to receive(:max_graphql_pages).and_return(1)

        stub_request(:post, "https://github.fake/api/v3/graphql").
          with(body: /\(first: 3\)/).
          to_return(status: 200, body: File.read(fixture("graphql-output/pending-members-page1.json")))

        expect(logger).to receive(:fatal).with("Abort reading pending members of kittensinc: more than 1 pages of results")
        expect { subject.send(:pending_members_from_graphql) }.to raise_error("GraphQL pagination limit exceeded")
      end
    end
  end

  describe "#graphql_http_post" do
    let(:answer) { { "foo" => "bar" } }
    let(:query) { "my query here" }

    it "reconnects and retries after the connection times out" do
      response = instance_double(Net::HTTPOK, code: "200", body: JSON.generate(answer))
      timed_out_http = Net::HTTP.new("github.fake", 443)
      replacement_http = Net::HTTP.new("github.fake", 443)

      expect(Net::HTTP).to receive(:new).
        with("github.fake", 443).
        twice.
        and_return(timed_out_http, replacement_http)
      expect(timed_out_http).to receive(:use_ssl=).with(true)
      expect(timed_out_http).to receive(:start)
      expect(timed_out_http).to receive(:request).
        and_raise(Net::ReadTimeout, "execution expired")
      expect(timed_out_http).to receive(:started?).and_return(true)
      expect(timed_out_http).to receive(:finish)
      expect(replacement_http).to receive(:use_ssl=).with(true)
      expect(replacement_http).to receive(:start)
      expect(replacement_http).to receive(:request).and_return(response)
      expect_any_instance_of(Object).to receive(:sleep).with(1).once
      expect(logger).to receive(:warn).ordered.
        with("Net::ReadTimeout Net::ReadTimeout with \"execution expired\"")
      expect(logger).to receive(:warn).ordered.
        with("GraphQL failed on try 1 of 3. Will retry.")

      expect(subject.send(:graphql_http_post, query)).to eq(code: 200, data: answer)
    end

    it "returns immediately for success" do
      expect(subject).to receive(:graphql_http_post_real).with(query).and_return(code: 200, data: answer)
      expect_any_instance_of(Object).not_to receive(:sleep)
      expect(logger).not_to receive(:warn)
      expect(logger).not_to receive(:error)

      response = subject.send(:graphql_http_post, query)
      expect(response[:code]).to eq(200)
      expect(response[:data]).to eq(answer)
    end

    it "returns immediately for 404" do
      expect(subject).to receive(:graphql_http_post_real).with(query).and_return(code: 404, data: answer)
      expect_any_instance_of(Object).not_to receive(:sleep)
      expect(logger).not_to receive(:warn)
      expect(logger).not_to receive(:error)

      response = subject.send(:graphql_http_post, query)
      expect(response[:code]).to eq(404)
      expect(response[:data]).to eq(answer)
    end

    it "retries for 500" do
      expect(subject).to receive(:graphql_http_post_real).with(query).and_return({ code: 500, data: answer }, { code: 200, data: answer })
      expect_any_instance_of(Object).to receive(:sleep).with(1).exactly(1).times
      expect(logger).to receive(:warn).with("GraphQL failed on try 1 of 3. Will retry.")
      expect(logger).not_to receive(:error)

      response = subject.send(:graphql_http_post, query)
      expect(response[:code]).to eq(200)
      expect(response[:data]).to eq(answer)
    end

    it "gives up and returns the last failure when tries are exceeded" do
      fail_hash = { code: 502, data: answer }
      expect(subject).to receive(:graphql_http_post_real).with(query).and_return(fail_hash, fail_hash, fail_hash)
      expect_any_instance_of(Object).to receive(:sleep).with(1).exactly(1).times
      expect_any_instance_of(Object).to receive(:sleep).with(2).exactly(1).times
      expect(logger).to receive(:warn).with("GraphQL failed on try 1 of 3. Will retry.")
      expect(logger).to receive(:warn).with("GraphQL failed on try 2 of 3. Will retry.")
      expect(logger).to receive(:error).with("Query still failing after 3 tries (last code: 502). Giving up.")

      response = subject.send(:graphql_http_post, query)
      expect(response[:code]).to eq(502)
      expect(response[:data]).to eq(answer)
    end
  end

  describe "#graphql_http_post_real" do
    it "reuses a started HTTP connection across requests" do
      answer = { "foo" => "bar" }
      response = instance_double(Net::HTTPOK, code: "200", body: JSON.generate(answer))
      http = Net::HTTP.new("github.fake", 443)

      expect(Net::HTTP).to receive(:new).with("github.fake", 443).once.and_return(http)
      expect(http).to receive(:use_ssl=).with(true).once
      expect(http).to receive(:start).once
      expect(http).to receive(:request).twice.and_return(response)

      2.times do
        expect(subject.send(:graphql_http_post_real, "nonsense")).to eq(code: 200, data: answer)
      end
    end

    context "run id header" do
      let(:http) { Net::HTTP.new("github.fake", 443) }
      let(:response) { instance_double(Net::HTTPOK, code: "200", body: "{}") }

      before { subject.instance_variable_set(:@graphql_http, http) }

      it "sends the CI run id when GITHUB_RUN_ID is set" do
        stub_const("ENV", ENV.to_h.merge("GITHUB_RUN_ID" => "12345"))
        expect(http).to receive(:request) do |request|
          expect(request["X-Entitlements-Run-Id"]).to eq("12345")
          response
        end

        subject.send(:graphql_http_post_real, "nonsense")
      end

      it "omits the header when GITHUB_RUN_ID is not set" do
        stub_const("ENV", ENV.to_h.except("GITHUB_RUN_ID"))
        expect(http).to receive(:request) do |request|
          expect(request.key?("X-Entitlements-Run-Id")).to be(false)
          response
        end

        subject.send(:graphql_http_post_real, "nonsense")
      end
    end

    it "discards a failed connection so the next request reconnects" do
      answer = { "foo" => "bar" }
      response = instance_double(Net::HTTPOK, code: "200", body: JSON.generate(answer))
      failed_http = Net::HTTP.new("github.fake", 443)
      replacement_http = Net::HTTP.new("github.fake", 443)

      expect(Net::HTTP).to receive(:new).with("github.fake", 443).twice.and_return(failed_http, replacement_http)
      expect(failed_http).to receive(:use_ssl=).with(true)
      expect(failed_http).to receive(:start)
      expect(failed_http).to receive(:request).and_raise(EOFError, "closed connection")
      expect(failed_http).to receive(:started?).and_return(true)
      expect(failed_http).to receive(:finish)
      expect(replacement_http).to receive(:use_ssl=).with(true)
      expect(replacement_http).to receive(:start)
      expect(replacement_http).to receive(:request).and_return(response)
      expect(logger).to receive(:error).
        with("Caught EOFError POSTing to https://github.fake/api/v3/graphql: closed connection")

      expect(subject.send(:graphql_http_post_real, "nonsense")).to eq(code: 500, data: nil)
      expect(subject.send(:graphql_http_post_real, "nonsense")).to eq(code: 200, data: answer)
    end

    it "logs a warning if a failed connection cannot be closed" do
      http = instance_double(Net::HTTP, started?: true)
      subject.instance_variable_set(:@graphql_http, http)

      expect(http).to receive(:finish).and_raise(IOError, "already closed")
      expect(logger).to receive(:warn).with("Failed to close GraphQL connection: already closed")
      expect(subject.send(:reset_graphql_http)).to be_nil
    end

    it "returns code=200 and parsed JSON for a successful response" do
      answer = { "foo" => ["bar", "baz" => "fizz"] }
      stub_request(:post, "https://github.fake/api/v3/graphql").to_return(status: 200, body: JSON.generate(answer))
      response = subject.send(:graphql_http_post_real, "nonsense")
      expect(response).to eq(code: 200, data: answer)
    end

    it "logs at warn and returns a retryable response for a read timeout" do
      timeout = Net::ReadTimeout.new
      stub_request(:post, "https://github.fake/api/v3/graphql").to_raise(timeout)
      expect(logger).to receive(:warn).with("#{timeout.class} #{timeout.message}")
      response = subject.send(:graphql_http_post_real, "nonsense")
      expect(response).to eq(code: 500, data: nil)
    end

    it "logs at error and returns code=500 and exception message for an unhandled exception" do
      exc = StandardError.new("Oh no you don't")
      stub_request(:post, "https://github.fake/api/v3/graphql").to_raise(exc)
      expect(logger).to receive(:error).with("Caught StandardError POSTing to https://github.fake/api/v3/graphql: Oh no you don't")
      response = subject.send(:graphql_http_post_real, "nonsense")
      expect(response).to eq(code: 500, data: nil)
    end

    it "logs at error and returns code and body for a non-200 4xx response" do
      answer = { "errors" => ["message" => "Something busted"] }
      stub_request(:post, "https://github.fake/api/v3/graphql").to_return(status: 429, body: JSON.generate(answer))
      expect(logger).to receive(:error).with("POST to https://github.fake/api/v3/graphql returned HTTP Code 429 and Body: #{JSON.generate(answer)}")
      response = subject.send(:graphql_http_post_real, "nonsense")
      expect(response).to eq(code: 429, data: { "body" => JSON.generate(answer) })
    end

    it "logs at warn and returns code and body for a 5xx response (retryable)" do
      body = '{"message": "We couldn\'t respond to your request in time. Sorry about that."}'
      stub_request(:post, "https://github.fake/api/v3/graphql").to_return(status: 504, body:)
      expect(logger).to receive(:warn).with("POST to https://github.fake/api/v3/graphql returned HTTP Code 504 and Body: #{body}")
      response = subject.send(:graphql_http_post_real, "nonsense")
      expect(response).to eq(code: 504, data: { "body" => body })
    end

    it "logs at error and returns raw text for JSON parsing error" do
      answer = "mor chicken mor rewardz!"
      stub_request(:post, "https://github.fake/api/v3/graphql").to_return(status: 200, body: answer)
      expect(logger).to receive(:error).with("JSON::ParserError unexpected character: 'mor' at line 1 column 1: \"mor chicken mor rewardz!\"")
      response = subject.send(:graphql_http_post_real, "nonsense")
      expect(response).to eq(code: 500, data: { "body" => "mor chicken mor rewardz!" })
    end

    it "logs at warn and returns when errors are reported in a 200" do
      answer = { "errors" => ["ENOTENOUGHCHICKEn"] }
      stub_request(:post, "https://github.fake/api/v3/graphql").to_return(status: 200, body: JSON.generate(answer))
      expect(logger).to receive(:warn).with("Errors reported: [\"ENOTENOUGHCHICKEn\"]")
      response = subject.send(:graphql_http_post_real, "nonsense")
      expect(response).to eq(code: 500, data: answer)
    end
  end
end
