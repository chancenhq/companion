require "test_helper"

class InvitationMailerTest < ActionMailer::TestCase
  test "delivery removes an invitation from seats claimable by email alone" do
    invitation = invitations(:one)
    delivery = InvitationMailer.invite_email(invitation)
    assert_equal invitation, Invitation.seat_for(invitation.email)

    delivery.deliver_now

    assert invitation.reload.emailed?
    assert_nil Invitation.seat_for(invitation.email)
  end

  test "a suppressed delivery does not verify the invitation token" do
    invitation = invitations(:one)
    delivery = InvitationMailer.invite_email(invitation)
    delivery.message.perform_deliveries = false

    delivery.deliver_now

    assert_not invitation.reload.emailed?
  end

  test "invite_email" do
    invitation = invitations(:one)

    mail = InvitationMailer.invite_email(invitation)

    assert_equal I18n.t(
      "invitation_mailer.invite_email.subject",
      inviter: invitation.inviter.display_name,
      product_name: Rails.configuration.x.product_name
    ), mail.subject
    assert_equal [ invitation.email ], mail.to
    assert_equal [ "hello@example.com" ], mail.from
    assert_match "accept", mail.body.encoded
  end
end
