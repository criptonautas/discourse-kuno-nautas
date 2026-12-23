# frozen_string_literal: true

module Jobs
  # Walks every live campaign wallet, asks it what came in, and records what is
  # new. Nothing here can spend: these are watch-only wallets built from a view
  # key. Closed campaigns have no wallet row any more, so they are not walked.
  class MoneroCampaignsSync < ::Jobs::Scheduled
    every 10.minutes

    def execute(_args)
      return unless SiteSetting.kuno_nautas_enabled
      return unless DiscourseMoneroTips::MoneroWalletRpc.configured?

      rpc = DiscourseMoneroTips::MoneroWalletRpc.new

      DiscourseKunoNautas.each_wallet do |topic_id, wallet|
        next if wallet["status"] == "pending"
        next unless Topic.exists?(topic_id)

        # A wallet that failed is tried again every run, so one RPC outage does
        # not stop a campaign for good: a failed build is rebuilt while the key
        # is still readable, a failed sync simply runs again.
        if wallet["restore_height"].nil?
          Jobs.enqueue(:create_monero_campaign_wallet, topic_id: topic_id) if wallet["view_key"]
          next
        end

        DiscourseMoneroTips::MoneroWalletRpc.with_lock do
          rpc.close_wallet
          rpc.open_wallet(wallet["wallet"])
          rpc.refresh
          transfers = rpc.incoming_transfers
          record(topic_id, transfers, own_txids(rpc, transfers))
          rpc.close_wallet
        end

        if wallet["status"] == "error"
          DiscourseKunoNautas.store_wallet(
            topic_id,
            wallet.merge("status" => "ready", "error" => nil),
          )
        end
      rescue DiscourseMoneroTips::MoneroWalletRpc::Error => e
        DiscourseKunoNautas.set_wallet_error(topic_id, e.message)
      end
    end

    private

    # Unlike tips, transfers to any address count: the whole wallet is the
    # campaign, whether it was paid on the forum or on Kuno. A subaddress minted
    # for a donor additionally says who it was. Transactions the wallet sent
    # itself are not donations: what comes in from them is change.
    def record(topic_id, transfers, own)
      minimum = (SiteSetting.monero_tips_min_amount.to_f * DiscourseKunoNautas::ATOMIC_UNITS).round
      required = SiteSetting.monero_tips_min_confirmations

      MoneroCampaignDonation.where(topic_id: topic_id, txid: own).delete_all

      transfers.each do |transfer|
        next if own.include?(transfer["txid"])

        amount = transfer["amount"].to_i
        next if amount < minimum

        mapping = MoneroCampaignAddress.find_by(topic_id: topic_id, address: transfer["address"])
        # A payment older than the subaddress being handed out cannot be that
        # donor's. Block times are miner-set and may run behind, hence the margin.
        if mapping && Time.at(transfer["timestamp"].to_i) < mapping.created_at - 2.hours
          mapping = nil
        end
        confirmations = transfer["confirmations"].to_i

        donation =
          MoneroCampaignDonation.find_or_initialize_by(
            topic_id: topic_id,
            txid: transfer["txid"],
            address: transfer["address"],
          )
        was_confirmed = donation.confirmed

        donation.donor_id = mapping&.donor_id
        donation.amount = amount
        donation.confirmations = confirmations
        donation.confirmed = confirmations >= required
        donation.received_at ||= Time.at(transfer["timestamp"].to_i).utc
        donation.save!

        next if !donation.confirmed || was_confirmed

        DiscourseEvent.trigger(:monero_campaign_donation_confirmed, donation)
      end
    end

    # A donor's change goes back to the donor, so several outputs of one
    # transaction landing here mean the wallet paid itself. Change from a payment
    # elsewhere is a single output, so there the inputs have to be looked at.
    def own_txids(rpc, transfers)
      by_txid = transfers.group_by { |transfer| transfer["txid"] }
      paid_itself = by_txid.select { |_, group| group.sum { |t| t["amounts"]&.size || 1 } > 1 }.keys

      paid_itself | spending_txids(rpc, by_txid.keys)
    end

    # A view key cannot see spends, but every input names the 16 outputs it may be
    # spending. When each input names one this wallet received, the wallet sent it:
    # a donor's decoys hit one of a campaign's few outputs only by rare chance.
    def spending_txids(rpc, txids)
      return [] if SiteSetting.kuno_nautas_monerod_url.blank? || txids.size < 2

      # monero-tips has no public method for this call.
      outputs = rpc.send(:call, "incoming_transfers", transfer_type: "all")["transfers"] || []
      received = outputs.map { |output| output["global_index"] }.to_set

      # A restricted node answers for at most 100 transactions at a time.
      txids
        .each_slice(100)
        .flat_map { |slice| fetch_transactions(slice) }
        .select do |tx|
          JSON.parse(tx["as_json"])["vin"].all? do |input|
            # Offsets are relative, each to the one before.
            index = 0
            offsets = input.dig("key", "key_offsets").to_a
            offsets.any? { |offset| received.include?(index += offset) }
          end
        end
        .map { |tx| tx["tx_hash"] }
    end

    def fetch_transactions(txids)
      uri = URI.join(SiteSetting.kuno_nautas_monerod_url, "/get_transactions")
      http = FinalDestination::HTTP.new(uri.hostname, uri.port)
      http.use_ssl = uri.scheme == "https"
      # Like the wallet RPC, the node lives on a private network by design.
      http.allow_private_addresses = true if http.respond_to?(:allow_private_addresses=)

      response =
        http.start do
          http.post(
            uri.request_uri,
            { txs_hashes: txids, decode_as_json: true, prune: true }.to_json,
            "Content-Type" => "application/json",
          )
        end

      txs = JSON.parse(response.body)["txs"] || []
      if txs.size != txids.size
        raise DiscourseMoneroTips::MoneroWalletRpc::Error, "monerod: transactions missing"
      end
      txs
    rescue JSON::ParserError,
           Timeout::Error,
           SystemCallError,
           SocketError,
           Net::ProtocolError,
           URI::Error => e
      raise DiscourseMoneroTips::MoneroWalletRpc::Error, "monerod: #{e.message}"
    end
  end
end
