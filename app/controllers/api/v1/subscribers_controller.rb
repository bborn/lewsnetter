# Api::V1::ApplicationController is in the starter repository and isn't
# needed for this package's unit tests, but our CI tests will try to load this
# class because eager loading is set to `true` when CI=true.
# We wrap this class in an `if` statement to circumvent this issue.
if defined?(Api::V1::ApplicationController)
  class Api::V1::SubscribersController < Api::V1::ApplicationController
    account_load_and_authorize_resource :subscriber, through: :team, through_association: :subscribers,
      except: [:bulk, :destroy_by_external_id]

    # GET /api/v1/teams/:team_id/subscribers
    def index
      # Newest first so the account UI (which delegates its JSON here) and API
      # consumers both get recency order, not raw insertion order.
      @subscribers = @subscribers.reorder(created_at: :desc, id: :desc)
    end

    # GET /api/v1/subscribers/:id
    def show
    end

    # POST /api/v1/teams/:team_id/subscribers
    #
    # Idempotent upsert when external_id is present and matches an existing
    # subscriber on this team — the row is updated in place and 200 is
    # returned. Otherwise this falls back to vanilla create (201).
    #
    # `subscribed: true` never puts back somebody who left (see
    # Subscribers::Sync). The answer then has `subscribed: false`.
    def create
      if subscriber_params[:external_id].present?
        existing = @team.subscribers.find_by(external_id: subscriber_params[:external_id])
        if existing
          @subscriber = existing
          ::Subscribers::Sync.save!(@subscriber, subscriber_params.except(:external_id))
          return render :show, status: :ok, location: [:api, :v1, @subscriber]
        end
      end

      ::Subscribers::Sync.save!(@subscriber)
      render :show, status: :created, location: [:api, :v1, @subscriber]
    rescue ActiveRecord::RecordInvalid
      render json: @subscriber.errors, status: :unprocessable_entity
    end

    # PATCH/PUT /api/v1/subscribers/:id
    #
    # About one person, so this can resubscribe them.
    def update
      if @subscriber.update_by_hand(subscriber_params)
        render :show
      else
        render json: @subscriber.errors, status: :unprocessable_entity
      end
    end

    # DELETE /api/v1/subscribers/:id
    def destroy
      @subscriber.destroy
    end

    # POST /api/v1/teams/:team_id/subscribers/bulk
    #
    # NDJSON streaming upsert — one subscriber payload per line. Designed for
    # backfill from a source app. Each row is atomic; partial batch success
    # is normal. `left_unsubscribed` counts the people sent as subscribed who
    # stay off because they left (see Subscribers::Sync); that isn't an error.
    def bulk
      @team = Team.find(params[:team_id])
      authorize! :create, @team.subscribers.new

      summary = {processed: 0, created: 0, updated: 0, left_unsubscribed: 0, errors: []}
      body = request.body
      body.rewind if body.respond_to?(:rewind)
      body.each_line.with_index(1) do |raw, line_number|
        line = raw.strip
        next if line.empty?

        summary[:processed] += 1
        begin
          row = JSON.parse(line).deep_symbolize_keys
          row[:custom_attributes] = row.delete(:attributes) if row.key?(:attributes)
          if row.key?(:custom_attributes)
            raise ArgumentError, "attributes must be an object" unless row[:custom_attributes].is_a?(Hash)
            row[:custom_attributes] = ::Subscribers::AttributeNormalizer.call(row[:custom_attributes])
          end

          outcome, left = Subscriber.transaction(requires_new: true) do
            company = upsert_company(row.delete(:company))
            fields = row.slice(:email, :name, :subscribed, :custom_attributes)
            fields[:company] = company if company

            if row[:external_id].present? && (existing = @team.subscribers.find_by(external_id: row[:external_id]))
              [:updated, ::Subscribers::Sync.save!(existing, fields)]
            else
              [:created, ::Subscribers::Sync.save!(@team.subscribers.new, fields.merge(external_id: row[:external_id]))]
            end
          end
          summary[outcome] += 1
          summary[:left_unsubscribed] += 1 if left
        rescue JSON::ParserError => e
          summary[:errors] << {line: line_number, error: "Invalid JSON: #{e.message}"}
        rescue ActiveRecord::RecordInvalid => e
          summary[:errors] << {line: line_number, error: e.record.errors.full_messages.to_sentence}
        rescue => e
          summary[:errors] << {line: line_number, error: e.message}
        end
      end

      render json: summary
    end

    # DELETE /api/v1/teams/:team_id/subscribers/by_external_id/:external_id
    #
    # GDPR-style hard delete by source-app external_id, so the caller doesn't
    # need to know the internal Lewsnetter ID.
    def destroy_by_external_id
      @team = Team.find(params[:team_id])
      target = @team.subscribers.find_by!(external_id: params[:external_id])
      authorize! :destroy, target
      target.destroy
      head :no_content
    end

    private

    # Upsert a Company from a subscriber payload's optional `company` block and
    # return it (or nil when absent / lacking an external_id). Generic and
    # source-agnostic: keyed on external_id, scoped to the team, custom
    # attributes merged (last write wins). Mirrors the Intercom-style pattern
    # where each contact carries its company inline, so the receiver
    # find-or-creates and links — no separate company endpoint required.
    #
    #   {"external_id": "u_1", "email": "...", "company": {
    #      "external_id": "t_42", "name": "Acme", "attributes": {"plan": "pro"}}}
    def upsert_company(payload)
      return nil if payload.blank?
      payload = payload.deep_symbolize_keys
      external_id = payload[:external_id].presence
      return nil if external_id.nil?

      attrs = payload[:attributes] || payload[:custom_attributes] || {}
      attrs = ::Subscribers::AttributeNormalizer.call(attrs) if attrs.present?

      company = @team.companies.find_or_initialize_by(external_id: external_id)
      company.name = payload[:name].presence || company.name.presence || external_id
      company.custom_attributes = (company.custom_attributes || {}).deep_stringify_keys
        .merge(attrs.deep_stringify_keys)
      company.save!
      company
    end

    module StrongParameters
      # Only allow a list of trusted parameters through.
      def subscriber_params
        strong_params = params.require(:subscriber).permit(
          *permitted_fields,
          :external_id,
          :email,
          :name,
          :subscribed,
          # 🚅 super scaffolding will insert new fields above this line.
          *permitted_arrays,
          # 🚅 super scaffolding will insert new arrays above this line.
          custom_attributes: {}
        )

        # The OpenAPI doc generator (BulletTrain::Api::StrongParametersReporter)
        # invokes this method with a synthetic `params` that only implements
        # `require`/`permit`. Anything past the permit call (subscript access,
        # process_params, etc.) blows up in that mode — and the reporter only
        # needs the filter list anyway. Bail early when we're not in a real
        # request.
        return strong_params unless params.respond_to?(:[])

        # The API surfaces `attributes:` to source apps (Intercom-style); we
        # store it as `custom_attributes` because ActiveRecord reserves
        # `attributes` as an instance method name.
        attributes = if params[:subscriber].respond_to?(:key?) && params[:subscriber].key?(:attributes)
          value = params[:subscriber][:attributes]
          raise ActionController::BadRequest, "attributes must be an object" unless value.is_a?(ActionController::Parameters)
          value.permit!.to_h
        else
          strong_params[:custom_attributes]&.to_h
        end
        strong_params[:custom_attributes] = ::Subscribers::AttributeNormalizer.call(attributes) if attributes

        process_params(strong_params)

        strong_params
      end
    end

    include StrongParameters
  end
else
  class Api::V1::SubscribersController
  end
end
