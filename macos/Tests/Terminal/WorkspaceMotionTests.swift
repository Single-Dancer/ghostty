import SwiftUI
import Testing
@testable import Ghostty

struct WorkspaceMotionTests {
    @Test func disclosureUsesCriticallyDampedSpringAtReferenceSize() {
        #expect(WorkspaceMotion.disclosureSpring(rowCount: 10) == .spring(response: 0.17, dampingFraction: 1))
    }

    @Test func massChangesWithExtentAndStopsGrowingAtTheRowBudget() {
        let row = WorkspaceMotion.spring(extent: 42)
        let project = WorkspaceMotion.spring(extent: 840)
        #expect(row != project)
        #expect(project == WorkspaceMotion.spring(extent: 1_680))
        #expect(WorkspaceMotion.disclosureSpring(rowCount: 1) == row)
        #expect(WorkspaceMotion.disclosureSpring(rowCount: 20) == project)
        #expect(WorkspaceMotion.disclosureSpring(rowCount: 21) == nil)
    }

    @Test func revealKeepsVisibleMotionAndReleasesTheSubpixelTail() {
        #expect(WorkspaceMotion.disclosureProgress(0.0005, target: 0) == 0)
        #expect(WorkspaceMotion.disclosureProgress(0.9995, target: 1) == 1)
        #expect(WorkspaceMotion.disclosureProgress(0.001, target: 0) == 0.001)
        #expect(WorkspaceMotion.disclosureProgress(0.999, target: 1) == 0.999)
        #expect(WorkspaceMotion.disclosureProgress(-0.1, target: 1) == 0)
        #expect(WorkspaceMotion.disclosureProgress(1.1, target: 0) == 1)
    }
}
