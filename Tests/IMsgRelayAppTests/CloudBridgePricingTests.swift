import Foundation
import RelayMCP
import Testing

@testable import IMsgRelayApp

struct CloudBridgePricingTests {
  @Test func newLicenseOfferUsesAnnualPricing() {
    #expect(CloudBridgePricing.buyTitle == "Buy License ($10 USD/year)")
    #expect(
      CloudBridgeEnvironment.production.defaultPricingURL.absoluteString
        == "https://mac-relay.com/pricing")
    #expect(
      CloudBridgeEnvironment.staging.defaultPricingURL.absoluteString
        == "https://staging.mac-relay.com/pricing")
  }

  @Test func freeTrialDoesNotAdvertiseTheInternalBillingInterval() {
    #expect(CloudBridgePricing.planLabel(.standardMonthly, isTrial: true) == "Free test drive")
  }

  @Test func existingPlansShowCadenceWithoutAssumingRenewalPrice() throws {
    for (id, label) in [
      ("standard_monthly", "Monthly"), ("standard_yearly", "Yearly"), ("other", "other"),
    ] {
      let plan = try JSONDecoder().decode(CloudPlan.self, from: JSONEncoder().encode(id))
      #expect(CloudBridgePricing.planLabel(plan, isTrial: false) == label)
      #expect(plan.rawValue == id)
    }
  }
}
