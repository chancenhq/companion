class InvitationMailer < ApplicationMailer
  # Only a delivered token can establish ownership of the invited address.
  after_deliver do
    @invitation.update_column(:email_sent_at, Time.current) if message.perform_deliveries
  end

  def invite_email(invitation)
    @invitation = invitation
    @accept_url = accept_invitation_url(@invitation.token)

    mail(
      to: @invitation.email,
      subject: t(
        ".subject",
        inviter: @invitation.inviter.display_name,
        product_name: product_name
      )
    )
  end
end
