// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.37;

import 'forge-std/Test.sol';
import '../../../contracts/modules/decentralized-resolution-module/DecentralizedResolutionModule.sol';
import '../../../contracts/modules/decentralized-resolution-module/DRMAdminFacet.sol';

contract IncompatibleAdminFacet {
    function adminFacetStorageLayoutId() external pure returns (bytes32) {
        return keccak256('SEW_DRM_ADMIN_FACET_STORAGE_V0');
    }
}

/**
 * @title AdminFacetZeroAddressTest
 * @notice Guards the adminFacet pointer against invalid implementations.
 * @dev Aderyn L-13 (address set without checks) review: adminFacet is a "must
 *      never be zero" binding. DecentralizedResolutionModule::_delegateAdmin
 *      reverts AdminFacetNotSet() when adminFacet is address(0), so zero is never
 *      a legitimate configured value — only an error state. These tests pin the
 *      set-time rejection for zero, code-less, and storage-incompatible facets
 *      on both the bootstrap and TIMELOCK-rotation paths.
 */
contract AdminFacetZeroAddressTest is Test {
    bytes32 public constant ROLE_TIMELOCK = keccak256('ROLE_TIMELOCK');

    address public owner;
    address public timelock;

    function setUp() public {
        owner = address(this);
        timelock = makeAddr('timelock');
    }

    function test_drm_setAdminFacet_zero_reverts_on_bootstrap() public {
        DecentralizedResolutionModule drm = new DecentralizedResolutionModule(owner);
        // First (bootstrap) call is authorized to DEFAULT_ADMIN_ROLE (owner).
        vm.expectRevert(abi.encodeWithSelector(DecentralizedResolutionModule.ZeroAddress.selector, 'adminFacet'));
        drm.setAdminFacet(address(0));
    }

    function test_drm_setAdminFacet_zero_reverts_on_rotation() public {
        DecentralizedResolutionModule drm = new DecentralizedResolutionModule(owner);
        drm.setAdminFacet(address(new DRMAdminFacet()));
        drm.grantRole(ROLE_TIMELOCK, timelock);

        vm.prank(timelock);
        vm.expectRevert(abi.encodeWithSelector(DecentralizedResolutionModule.ZeroAddress.selector, 'adminFacet'));
        drm.setAdminFacet(address(0));
    }

    function test_drm_setAdminFacet_rejectsCodeLessFacet() public {
        DecentralizedResolutionModule drm = new DecentralizedResolutionModule(owner);
        address codeLess = makeAddr('code-less-facet');
        vm.expectRevert(abi.encodeWithSelector(DecentralizedResolutionModule.InvalidAdminFacet.selector, codeLess));
        drm.setAdminFacet(codeLess);
    }

    function test_drm_setAdminFacet_rejectsIncompatibleStorageLayout() public {
        DecentralizedResolutionModule drm = new DecentralizedResolutionModule(owner);
        address incompatible = address(new IncompatibleAdminFacet());
        vm.expectRevert(
            abi.encodeWithSelector(DecentralizedResolutionModule.InvalidAdminFacet.selector, incompatible)
        );
        drm.setAdminFacet(incompatible);
    }

    function test_drm_setAdminFacet_rejectsIncompatibleRotationAndPreservesCurrentFacet() public {
        DecentralizedResolutionModule drm = new DecentralizedResolutionModule(owner);
        DRMAdminFacet originalFacet = new DRMAdminFacet();
        drm.setAdminFacet(address(originalFacet));
        drm.grantRole(ROLE_TIMELOCK, timelock);
        address incompatible = address(new IncompatibleAdminFacet());

        vm.prank(timelock);
        vm.expectRevert(
            abi.encodeWithSelector(DecentralizedResolutionModule.InvalidAdminFacet.selector, incompatible)
        );
        drm.setAdminFacet(incompatible);

        assertEq(drm.adminFacet(), address(originalFacet));
    }
}
